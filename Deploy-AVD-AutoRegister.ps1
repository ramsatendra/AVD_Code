<#
.SYNOPSIS
  Deploy an Azure Virtual Desktop host pool (Personal or Pooled) and optionally create VMs that auto-install the AVD agent and attempt registration using the registration token.

.NOTES
  - Designed to be run interactively (prompts). Requires Az PowerShell modules and appropriate permissions.
  - Uses Invoke-AzVMRunCommand to run a best-effort registration script inside each VM (works via VM agent).
  - The registration step is "best-effort": agent binary locations or registration arguments may vary between agent versions. If automatic registration doesn't succeed, the token will be written on the VM for manual registration.

USAGE
  Save as Deploy-AVD-AutoRegister.ps1 and run in PowerShell with an authenticated Az session (Connect-AzAccount).
#>

# === Prereqs ================================================================
$requiredModules = @('Az.Accounts','Az.Resources','Az.Network','Az.Compute')
$missing = $requiredModules | Where-Object { -not (Get-Module -ListAvailable -Name $_) }
if ($missing) {
    Write-Host "Installing missing modules: $($missing -join ', ')" -ForegroundColor Yellow
    foreach ($m in $missing) { Install-Module -Name $m -Scope CurrentUser -Force -AllowClobber }
}
Import-Module Az.Accounts -ErrorAction Stop
Import-Module Az.Resources -ErrorAction Stop
Import-Module Az.Network -ErrorAction Stop
Import-Module Az.Compute -ErrorAction Stop

Write-Host "Signing in (if required)..." -ForegroundColor Cyan
Connect-AzAccount | Out-Null

# === Interactive inputs ====================================================
$subscriptionId = (Get-AzSubscription | Out-GridView -Title "Choose subscription for deployment" -PassThru).Id
Set-AzContext -SubscriptionId $subscriptionId

$location = Read-Host "Azure location (example: eastus2) [default: eastus2]" 
if (-not $location) { $location = 'eastus2' }

$rgName = Read-Host "Resource Group name [default: avd-rg]" 
if (-not $rgName) { $rgName = 'avd-rg' }

Write-Host "" -ForegroundColor Cyan
Write-Host "Select AVD type:" -ForegroundColor Green
Write-Host "  1) Personal (each VM assigned to a single user)"
Write-Host "  2) Multi-session (pooled desktops using multi-session image)"
$choice = Read-Host "Choose 1 or 2"
if ($choice -eq '1') {
    $hostPoolType = 'Personal'
    $personalAssignment = 'Direct'
} else {
    $hostPoolType = 'Pooled'
    $personalAssignment = $null
}

$hostPoolName = Read-Host "Host Pool name [default: avd-$($hostPoolType.ToLower())]" 
if (-not $hostPoolName) { $hostPoolName = "avd-$($hostPoolType.ToLower())" }

[int]$vmCount = Read-Host "Number of session hosts to create (enter 0 to skip VM creation) [default: 1]" 
if (-not $vmCount) { $vmCount = 1 }
$vmSize = Read-Host "VM size [default: Standard_DS2_v2]" 
if (-not $vmSize) { $vmSize = 'Standard_DS2_v2' }
$imageOffer = if ($hostPoolType -eq 'Pooled') { 'Windows-10' } else { 'Windows-10' }  # Change to appropriate offer/sku if you need a specific AVD image
$adminUser = Read-Host "VM local admin username [default: avdadmin]" 
if (-not $adminUser) { $adminUser = 'avdadmin' }
$adminPwd = Read-Host "VM local admin password (will be hidden)" -AsSecureString

# === Create RG & Network ==================================================
if (-not (Get-AzResourceGroup -Name $rgName -ErrorAction SilentlyContinue)) {
    Write-Host "Creating resource group $rgName..." -ForegroundColor Cyan
    New-AzResourceGroup -Name $rgName -Location $location | Out-Null
}

$vnetName = "${rgName}-vnet"
$subnetName = "${rgName}-subnet"
if (-not (Get-AzVirtualNetwork -Name $vnetName -ResourceGroupName $rgName -ErrorAction SilentlyContinue)) {
    Write-Host "Creating VNet $vnetName and subnet $subnetName..." -ForegroundColor Cyan
    $subnetConfig = New-AzVirtualNetworkSubnetConfig -Name $subnetName -AddressPrefix "10.0.0.0/24"
    New-AzVirtualNetwork -ResourceGroupName $rgName -Location $location -Name $vnetName -AddressPrefix '10.0.0.0/16' -Subnet $subnetConfig | Out-Null
}

# === Create Host Pool via REST API =======================================
Write-Host "Creating AVD Host Pool ($hostPoolName) of type $hostPoolType..." -ForegroundColor Cyan

$hostPoolBody = @{
    location = $location
    properties = @{
        friendlyName = $hostPoolName
        hostPoolType = $hostPoolType   # 'Pooled' or 'Personal'
        loadBalancerType = 'BreadthFirst'
        maxSessionLimit = 16
    }
}
if ($personalAssignment) { $hostPoolBody.properties.personalDesktopAssignmentType = $personalAssignment }

$hpJson = $hostPoolBody | ConvertTo-Json -Depth 8
$hpPath = "/subscriptions/$subscriptionId/resourceGroups/$rgName/providers/Microsoft.DesktopVirtualization/hostPools/$hostPoolName?api-version=2021-07-12"

Invoke-AzRest -Method Put -Path $hpPath -Body $hpJson | Out-Null
Write-Host "Host Pool created: $hostPoolName" -ForegroundColor Green

# === Create Application Group =============================================
$appGroupName = "$hostPoolName-DesktopAG"
$appGroupBody = @{
    location = $location
    properties = @{
        friendlyName = "$appGroupName"
        hostPoolArmPath = "/subscriptions/$subscriptionId/resourceGroups/$rgName/providers/Microsoft.DesktopVirtualization/hostPools/$hostPoolName"
        applicationGroupType = "Desktop"
    }
}
$appJson = $appGroupBody | ConvertTo-Json -Depth 8
$appPath = "/subscriptions/$subscriptionId/resourceGroups/$rgName/providers/Microsoft.DesktopVirtualization/applicationGroups/$appGroupName?api-version=2021-07-12"

Invoke-AzRest -Method Put -Path $appPath -Body $appJson | Out-Null
Write-Host "Application Group created: $appGroupName" -ForegroundColor Green

# === Generate registration token =========================================
Write-Host "Generating host-pool registration token (valid for short time)..." -ForegroundColor Cyan
$tokenResp = Invoke-AzRest -Method Post -Path "/subscriptions/$subscriptionId/resourceGroups/$rgName/providers/Microsoft.DesktopVirtualization/hostPools/$hostPoolName/createRegistrationInfo?api-version=2021-07-12" -Body '{}'
$tokenObj = ($tokenResp.Content | ConvertFrom-Json)
if ($tokenObj.properties -and $tokenObj.properties.token) {
    $regToken = $tokenObj.properties.token
    Write-Host "Registration token generated." -ForegroundColor Green
} else {
    Write-Warning "Could not retrieve registration token automatically. Exiting."; return
}

# === Helper: Wait for VM provisioning & agent readiness ===================
function Wait-ForVMReady {
    param(
        [string]$RG,
        [string]$VMName,
        [int]$TimeoutSeconds = 900
    )
    $start = Get-Date
    while ((Get-Date) -lt $start.AddSeconds($TimeoutSeconds)) {
        $vm = Get-AzVM -ResourceGroupName $RG -Name $VMName -Status -ErrorAction SilentlyContinue
        if ($vm -and $vm.Statuses) {
            $provisioning = $vm.ProvisioningState
            $agentStatus = ($vm.Statuses | Where-Object { $_.Code -like 'ProvisioningAgent/*' })
            if ($provisioning -eq 'Succeeded') {
                return $true
            }
        }
        Start-Sleep -Seconds 10
    }
    return $false
}

# === VM creation & auto-register =========================================
if ($vmCount -gt 0) {
    $subnet = (Get-AzVirtualNetwork -Name $vnetName -ResourceGroupName $rgName).Subnets | Where-Object Name -eq $subnetName
    for ($i = 1; $i -le $vmCount; $i++) {
        $vmName = "$hostPoolName-vm$i"
        Write-Host "Creating VM $vmName..." -ForegroundColor Cyan

        $cred = New-Object System.Management.Automation.PSCredential ($adminUser, $adminPwd)
        $nic = New-AzNetworkInterface -Name "$vmName-nic" -ResourceGroupName $rgName -Location $location -SubnetId $subnet.Id

        $vmConfig = New-AzVMConfig -VMName $vmName -VMSize $vmSize |
                    Set-AzVMOperatingSystem -Windows -ComputerName $vmName -Credential $cred -ProvisionVMAgent -EnableAutoUpdate |
                    Set-AzVMSourceImage -PublisherName "MicrosoftWindowsDesktop" -Offer $imageOffer -Skus "21h2" -Version "latest" |
                    Add-AzVMNetworkInterface -Id $nic.Id

        New-AzVM -ResourceGroupName $rgName -Location $location -VM $vmConfig -NoWait | Out-Null
        Write-Host "VM deploy started: $vmName" -ForegroundColor Green

        # Wait for provisioning succeeded (best-effort)
        Write-Host "Waiting for VM provisioning to complete (this may take several minutes)..." -ForegroundColor Yellow
        if (-not (Wait-ForVMReady -RG $rgName -VMName $vmName -TimeoutSeconds 900)) {
            Write-Warning "VM $vmName did not reach Succeeded state in time. Skipping auto-registration for this VM."; continue
        }

        # Run registration script inside VM using RunCommand (best-effort auto-registration)
        $runScript = @"
param([string]`$RegistrationToken)
Write-Output "Starting AVD agent install and registration..."
$ErrorActionPreference = 'Stop'

# --- Installer URLs (Microsoft-hosted installers; verify against docs) ---
# Official docs: https://learn.microsoft.com/en-us/azure/virtual-desktop/install-azure-virtual-desktop-agent
# These MSI blobs are published by Microsoft; update if Microsoft changes locations.
$links = @(
    'https://wvdportalstorage.blob.core.windows.net/wvdinstallers/WindowsVirtualDesktopAgent.msi',
    'https://wvdportalstorage.blob.core.windows.net/wvdinstallers/WindowsVirtualDesktopAgentBootloader.msi'
) 

$local = 'C:\Temp\wvd'
New-Item -Path $local -ItemType Directory -Force | Out-Null
foreach ($u in $links) {
    $file = Join-Path $local (Split-Path $u -Leaf)
    Write-Output "Downloading $u to $file"
    Invoke-WebRequest -Uri $u -OutFile $file -UseBasicParsing
    Write-Output "Installing $file"
    Start-Process -FilePath 'msiexec.exe' -ArgumentList "/i `"$file`" /qn /norestart" -Wait
}

# --- Attempt registration (best-effort) ---
$regExeCandidatePaths = @(
    'C:\Program Files\WindowsVirtualDesktop\Agent\RDAgent.exe',
    'C:\Program Files\WindowsVirtualDesktop\BootLoader\RegisterHost.exe'
)
$registered = $false
foreach ($p in $regExeCandidatePaths) {
    if (Test-Path $p) {
        try {
            Write-Output "Attempting registration using $p"
            & $p /register `$RegistrationToken 2>&1 | Out-File C:\Temp\register-output.txt -Append
            $registered = $true
            break
        } catch {
            Write-Output "Registration attempt with $p failed: $_"
        }
    }
}

if (-not $registered) {
    # Fallback: write token so operator can do manual registration.
    Set-Content -Path C:\Temp\AVD-Registration-Token.txt -Value $RegistrationToken
    Write-Output "Could not perform automatic registration; token written to C:\Temp\AVD-Registration-Token.txt"
}
"@

        Write-Host "Executing registration script on $vmName (this uses the VM agent's Run Command)..." -ForegroundColor Cyan
        try {
            Invoke-AzVMRunCommand -ResourceGroupName $rgName -VMName $vmName -CommandId 'RunPowerShellScript' -ScriptString $runScript -Parameter @{ 'RegistrationToken' = $regToken } -ErrorAction Stop | Out-Null
            Write-Host "Registration run command submitted for $vmName" -ForegroundColor Green
        } catch {
            Write-Warning "Could not run registration script on $vmName: $_. You can run the script manually inside the VM or check the boot logs."
        }
    }
    Write-Host "VM creation and registration attempts started. Monitor VM extension/Run Command output for detailed logs." -ForegroundColor Yellow
}

# === Verification checklist & final notes =================================
# Verification checklist (manual steps to confirm successful deployment):
#  1) Host pool exists in Azure Portal (Azure Virtual Desktop > Host pools).
#  2) Session hosts appear under the Host pool > Session hosts and show status 'Registered' or 'Available'.
#  3) On each VM, confirm the AVD agent service is present and running (look for "Windows Virtual Desktop Agent").
#  4) Review run-command output files on VM: C:\Temp\register-output.txt (registration attempts) and C:\Temp\AVD-Registration-Token.txt (fallback token if registration failed).
#  5) Assign a user to the Application Group and verify they can connect with the Remote Desktop client (or web client).

Write-Host "`nDone. Host Pool: $hostPoolName | RG: $rgName | Location: $location" -ForegroundColor Green
Write-Host "Verification checklist (perform these to confirm):" -ForegroundColor Cyan
Write-Host "  1) Confirm Host pool exists in Portal: check 'Host pools' blade." -ForegroundColor White
Write-Host "  2) Confirm session hosts are listed and registered in the Host pool." -ForegroundColor White
Write-Host "  3) On a session host VM, check for agent/service and logs: look at C:\Temp\register-output.txt and C:\Temp\AVD-Registration-Token.txt." -ForegroundColor White
Write-Host "  4) Assign a test user to the Application Group and try connecting via AVD client." -ForegroundColor White
Write-Host "  5) If registration failed, retrieve token from C:\Temp\AVD-Registration-Token.txt and register manually or re-run agent install with correct parameters." -ForegroundColor White
Write-Host "Next steps:" -ForegroundColor Cyan
Write-Host " - Review the official docs for agent installation and registration: https://learn.microsoft.com/en-us/azure/virtual-desktop/install-azure-virtual-desktop-agent" -ForegroundColor White
Write-Host " - Assign users to the Application Group (portal or REST)." -ForegroundColor White
Write-Host " - If desired, add domain-join, FSLogix and autoscale automation in future runs." -ForegroundColor White

# === End script ===========================================================
