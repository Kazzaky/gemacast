param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Install", "Uninstall")]
    [string]$Action
)

$ErrorActionPreference = "Stop"
$script:PortStart = 23555
$script:PortCount = 5
$script:PortEnd = $script:PortStart + $script:PortCount - 1
$script:RegistryKey = "HKLM:\SOFTWARE\EchaApriliyanto\Gemacast"
$script:NetshPath = Join-Path $env:SystemRoot "System32\netsh.exe"

function Get-PortRanges {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("tcp", "udp")]
        [string]$Protocol
    )

    $output = & $script:NetshPath int ipv4 show excludedportrange "protocol=$Protocol" 2>&1
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw "netsh could not list $Protocol excluded port ranges (exit code $exitCode): $($output -join ' ')"
    }

    $ranges = @()
    foreach ($line in $output) {
        if ("$line" -match '^\s*(?<start>\d+)\s+(?<end>\d+)(?:\s+\*)?\s*$') {
            $ranges += [pscustomobject]@{
                Start = [int]$Matches.start
                End = [int]$Matches.end
            }
        }
    }

    return $ranges
}

function Invoke-PortRangeChange {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("add", "delete")]
        [string]$Operation,
        [Parameter(Mandatory = $true)]
        [ValidateSet("tcp", "udp")]
        [string]$Protocol
    )

    $arguments = @(
        "int", "ipv4", $Operation, "excludedportrange",
        "protocol=$Protocol",
        "startport=$script:PortStart",
        "numberofports=$script:PortCount",
        "store=persistent"
    )
    $output = & $script:NetshPath @arguments 2>&1
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw "netsh could not $Operation the Gemacast $Protocol port range (exit code $exitCode): $($output -join ' ')"
    }
}

function Get-MarkerName {
    param([string]$Protocol)
    if ($Protocol -eq "tcp") {
        return "PortReservationTcpOwned"
    }

    return "PortReservationUdpOwned"
}

function Test-OwnedPortRange {
    param([string]$Protocol)

    $markerName = Get-MarkerName -Protocol $Protocol
    $marker = Get-ItemProperty -LiteralPath $script:RegistryKey -Name $markerName -ErrorAction SilentlyContinue
    if ($null -eq $marker) {
        return $false
    }

    return ([int]$marker.$markerName -eq 1)
}

function Set-OwnedPortRange {
    param([string]$Protocol)

    if (-not (Test-Path -LiteralPath $script:RegistryKey)) {
        New-Item -Path $script:RegistryKey -Force | Out-Null
    }

    $markerName = Get-MarkerName -Protocol $Protocol
    New-ItemProperty -LiteralPath $script:RegistryKey -Name $markerName -Value 1 -PropertyType DWord -Force | Out-Null
}

function Test-ExactPortRange {
    param([object[]]$Ranges)

    return (@($Ranges | Where-Object {
        $_.Start -eq $script:PortStart -and $_.End -eq $script:PortEnd
    }).Count -gt 0)
}

function Set-UpPortRange {
    param([string]$Protocol)

    $owned = Test-OwnedPortRange -Protocol $Protocol
    $ranges = @(Get-PortRanges -Protocol $Protocol)

    if (Test-ExactPortRange -Ranges $ranges) {
        if ($owned) {
            Write-Output "Gemacast already owns the $Protocol port reservation."
        } else {
            Write-Output "The $Protocol port reservation already exists; leaving it externally owned."
        }
        return
    }

    $overlaps = @($ranges | Where-Object {
        $_.Start -le $script:PortEnd -and $_.End -ge $script:PortStart
    })
    if ($overlaps.Count -gt 0) {
        Write-Warning "An existing $Protocol excluded range overlaps ports $script:PortStart-$script:PortEnd; Gemacast will not change it."
        return
    }

    Invoke-PortRangeChange -Operation "add" -Protocol $Protocol

    try {
        $updatedRanges = @(Get-PortRanges -Protocol $Protocol)
        if (-not (Test-ExactPortRange -Ranges $updatedRanges)) {
            throw "netsh reported success but the exact $Protocol reservation was not found."
        }

        Set-OwnedPortRange -Protocol $Protocol
        Write-Output "Gemacast created and recorded ownership of the $Protocol port reservation."
    } catch {
        # The range was absent before our successful add. Roll it back if we cannot
        # persist the ownership marker, otherwise a later uninstall could not
        # distinguish it from an administrator-owned reservation.
        try {
            $currentRanges = @(Get-PortRanges -Protocol $Protocol)
            if (Test-ExactPortRange -Ranges $currentRanges) {
                Invoke-PortRangeChange -Operation "delete" -Protocol $Protocol
            }
        } catch {
            Write-Warning "Could not roll back the unrecorded $Protocol reservation: $_"
        }
        throw
    }
}

function Remove-OwnedPortRange {
    param([string]$Protocol)

    if (-not (Test-OwnedPortRange -Protocol $Protocol)) {
        Write-Output "Gemacast has no ownership marker for the $Protocol port reservation; leaving it unchanged."
        return
    }

    $ranges = @(Get-PortRanges -Protocol $Protocol)
    if (-not (Test-ExactPortRange -Ranges $ranges)) {
        Write-Output "The owned $Protocol reservation is already absent; nothing to remove."
        return
    }

    Invoke-PortRangeChange -Operation "delete" -Protocol $Protocol

    $remainingRanges = @(Get-PortRanges -Protocol $Protocol)
    if (Test-ExactPortRange -Ranges $remainingRanges) {
        throw "The Gemacast-owned $Protocol reservation remains after netsh delete."
    }

    Write-Output "Removed the Gemacast-owned $Protocol port reservation."
}

if (-not (Test-Path -LiteralPath $script:NetshPath)) {
    throw "netsh.exe was not found at $script:NetshPath"
}

$errors = @()
foreach ($protocol in @("tcp", "udp")) {
    try {
        if ($Action -eq "Install") {
            Set-UpPortRange -Protocol $protocol
        } else {
            Remove-OwnedPortRange -Protocol $protocol
        }
    } catch {
        $message = "Gemacast $Action action failed for the $protocol reservation: $_"
        $errors += $message
        Write-Warning $message
    }
}

if ($errors.Count -gt 0) {
    throw ($errors -join [Environment]::NewLine)
}
