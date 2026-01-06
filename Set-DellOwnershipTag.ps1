<#
Set-DellOwnershipTag.ps1 (single-file)

- Reads ownership tag tables from JSON (default: tables.json next to this script)
- Works in WinPE or full Windows/OOBE
- Ensures DellBIOSProvider is available:
    - WinPE: copies DellBIOSProvider from USB root (e.g. D:\DellBIOSProvider) to
      X:\Windows\System32\WindowsPowerShell\v1.0\Modules, then Import-Module
    - Full OS: tries Install-Module if missing (best-effort), then Import-Module
- Arrow-key menu to pick country code
- Detects Dell model number (3-4 digits)
- Builds OwnershipTag = <CountryCode><ModelSuffix> and sets it, then validates
#>

[CmdletBinding()]
param(
    [string]$DataFile = ".\tables.json"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ---------------- Logging ----------------
function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO','WARN','ERROR','SUCCESS')][string]$Level = 'INFO'
    )

    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')

    $fg = switch ($Level) {
        'INFO'    { 'Cyan' }
        'SUCCESS' { 'Green' }
        'WARN'    { 'Yellow' }
        'ERROR'   { 'Red' }
        default   { 'Gray' }
    }

    Write-Host "[$ts][$Level] $Message" -ForegroundColor $fg
}



# ------------- Environment detection -------------
function Test-IsWinPE {
    return (Test-Path 'X:\Windows') -and (Get-PSDrive -Name X -ErrorAction SilentlyContinue)
}

# ---------------- Arrow-key selection menu ----------------
function Show-SelectionMenu {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][array]$Options, # each element: PSCustomObject with Code, Description
        [int]$DefaultIndex = 0
    )

    if ($Options.Count -eq 0) { throw "No options to show in menu." }
    $idx = [Math]::Min([Math]::Max($DefaultIndex, 0), $Options.Count - 1)

    $readKeyOpts =
        [System.Management.Automation.Host.ReadKeyOptions]::NoEcho -bor
        [System.Management.Automation.Host.ReadKeyOptions]::IncludeKeyDown

    while ($true) {
        Clear-Host
        $line = ('-' * 60)
        Write-Host $line
        Write-Host ("  " + $Title)
        Write-Host $line
        Write-Host ""
        Write-Host "Use UP/DOWN to move, ENTER to select, ESC to cancel"
        Write-Host ""

        for ($i = 0; $i -lt $Options.Count; $i++) {
            $opt = $Options[$i]
            $prefix = if ($i -eq $idx) { "> " } else { "  " }
            $fg = if ($i -eq $idx) { "White" } else { "Gray" }
            $bg = if ($i -eq $idx) { "DarkBlue" } else { "Black" }
            Write-Host ("{0}{1,-4} {2}" -f $prefix, $opt.Code, $opt.Description) -ForegroundColor $fg -BackgroundColor $bg
        }

        $key = $Host.UI.RawUI.ReadKey($readKeyOpts)
        switch ($key.VirtualKeyCode) {
            38 { if ($idx -gt 0) { $idx-- } }                    # Up
            40 { if ($idx -lt ($Options.Count - 1)) { $idx++ } } # Down
            13 { return $Options[$idx] }                         # Enter
            27 { throw "Selection cancelled by user." }          # Esc
            default { }
        }
    }
}

# ---------------- Load tables from JSON ----------------
function Load-TablesFromJson {
    param([Parameter(Mandatory)][string]$File)

    if (-not (Test-Path $File)) { throw "Data file not found: $File" }

    $json = Get-Content $File -Raw | ConvertFrom-Json

    if (-not $json.defaultCountry -or -not $json.countries -or -not $json.models) {
        throw "JSON must contain: defaultCountry, countries, models"
    }

    # countries: code => description  (make PSCustomObjects so .Code works)
    $countryList = @()
    foreach ($p in $json.countries.PSObject.Properties) {
        $countryList += [pscustomobject]@{
            Code        = $p.Name
            Description = [string]$p.Value
        }
    }

    # models: model key => suffix
    $modelMap = @{}
    foreach ($p in $json.models.PSObject.Properties) {
        $modelMap[$p.Name] = [string]$p.Value
    }

    return [pscustomobject]@{
        DefaultCountry = [string]$json.defaultCountry
        Countries      = $countryList
        Models         = $modelMap
    }
}

# ---------------- Dell model detection ----------------
function Get-DellModelNumeric {
    $fields = @(
        (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).Model,
        (Get-CimInstance Win32_BaseBoard     -ErrorAction SilentlyContinue).Product,
        (Get-CimInstance Win32_BIOS          -ErrorAction SilentlyContinue).SMBIOSBIOSVersion
    ) | Where-Object { $_ }

    foreach ($f in $fields) {
        if ($f -match '\b(\d{3,4})\b') { return $Matches[1] }
    }
    throw "Unable to determine Dell model (no 3-4 digit match found)."
}

# ---------------- OwnershipTag read/write ----------------
function Get-CurrentOwnershipTag {
    try {
        return (Get-Item 'DellSmbios:\SystemInformation\OwnershipTag' -ErrorAction Stop).CurrentValue
    } catch {
        try {
            return (Get-ItemProperty -Path 'DellSmbios:\SystemInformation\OwnershipTag' -Name CurrentValue -ErrorAction SilentlyContinue).CurrentValue
        } catch {
            return $null
        }
    }
}

function Set-OwnershipTag {
    param(
        [Parameter(Mandatory)][string]$Tag,
        [bool]$IsWinPE
    )
    if ($IsWinPE) {
        Set-Item -Path 'DellSmbios:\SystemInformation\OwnershipTag' -Value $Tag -ErrorAction Stop
    } else {
        Set-ItemProperty -Path 'DellSmbios:\SystemInformation\OwnershipTag' -Name 'CurrentValue' -Value $Tag -ErrorAction Stop
    }
}

# ---------------- DellBIOSProvider availability ----------------
function Ensure-DellBIOSProvider {
    param([bool]$IsWinPE)

    if ($IsWinPE) {
        Write-Log "WinPE detected." "INFO"
        try {
            Import-Module DellBIOSProvider -ErrorAction Stop
            Write-Log "DellBIOSProvider already available." "SUCCESS"
            return
        } catch {
            Write-Log "Module not present; searching drives for 'DellBIOSProvider'..." "WARN"
        }

        $dest = 'X:\Windows\System32\WindowsPowerShell\v1.0\Modules'
        if (-not (Test-Path $dest)) { New-Item -Path $dest -ItemType Directory -Force | Out-Null }

        $src = $null
        foreach ($dl in 'C','D','E','F','G','H','I','J','K','L','M','N','O','P','Q','R','S','T','U','V','W','Y','Z') {
            $candidate = "$dl`:\DellBIOSProvider"
            if (Test-Path $candidate) { $src = $candidate; break }
        }

        if (-not $src) {
            throw "DellBIOSProvider not found. Put the folder at the USB root (e.g. D:\DellBIOSProvider)."
        }

        Write-Log "Copying module from $src to $dest ..." "INFO"
        Copy-Item -Path $src -Destination $dest -Recurse -Force

        $dll = Join-Path $dest 'DellBIOSProvider\DellBIOSProvider.dll'
        if (Test-Path $dll) { Unblock-File -Path $dll -ErrorAction SilentlyContinue }

        Import-Module DellBIOSProvider -ErrorAction Stop
        Write-Log "DellBIOSProvider imported (from USB)." "SUCCESS"
    }
    else {
        Write-Log "Full OS / OOBE detected." "INFO"
        try {
            if (-not (Get-Module -ListAvailable -Name DellBIOSProvider)) {
                Write-Log "DellBIOSProvider not found locally; attempting Install-Module (best-effort)..." "WARN"
                Set-ExecutionPolicy Bypass -Scope Process -Force
                Install-Module DellBIOSProvider -Force -Scope AllUsers -ErrorAction Stop
            }
        } catch {
            Write-Log "Install-Module failed (continuing): $($_.Exception.Message)" "WARN"
        }

        Import-Module DellBIOSProvider -ErrorAction Stop
        Write-Log "DellBIOSProvider imported." "SUCCESS"
    }
}

# ---------------- Main ----------------
try {
    Set-ExecutionPolicy Bypass -Scope Process -Force
    Write-Log "Starting Dell Ownership Tag remediation..." "INFO"

    # Resolve DataFile path relative to script location if user didnâ€™t pass absolute path
    if (-not [System.IO.Path]::IsPathRooted($DataFile)) {
        $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
        $DataFile = Join-Path $scriptDir $DataFile
    }

    Write-Log "Using JSON: $DataFile" "INFO"
    $tables = Load-TablesFromJson -File $DataFile

    $countries = $tables.Countries
    $defaultCountryCode = $tables.DefaultCountry
    $models = $tables.Models

    # Default selection index based on JSON defaultCountry
    $defaultIndex = 0
    $codes = $countries | Select-Object -ExpandProperty Code
    for ($i = 0; $i -lt $codes.Count; $i++) {
        if ($codes[$i] -eq $defaultCountryCode) { $defaultIndex = $i; break }
    }

    # Country selection
    # $selected = Show-SelectionMenu -Title "Select Country Code (Default: $defaultCountryCode)" -Options $countries -DefaultIndex $defaultIndex
    $countryCode = 'CA'
    $countryDesc = ($countries | Where-Object Code -eq 'CA').Description
    Write-Log "Country locked to: CA ($countryDesc)" "SUCCESS"

    # WinPE/OOBE prep
    $isWinPE = [bool](Test-IsWinPE)
    Ensure-DellBIOSProvider -IsWinPE:$isWinPE

    # Model detect
    $model = Get-DellModelNumeric
    Write-Log "Detected model: $model" "INFO"

    # Resolve suffix keys (your JSON uses 5680_MAIN and 5680_TDS)
    $modelKey = $model
    if ($model -eq "5680") { $modelKey = "5680_MAIN" } # default per your doc

    if (-not $models.ContainsKey($modelKey)) {
        throw "Model key '$modelKey' not found in JSON models table."
    }

    $suffix = $models[$modelKey]

    # Build tag
    $ownershipTag = "$countryCode$suffix"
    Write-Host "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))][INFO] Computed Ownership Tag: " -ForegroundColor Cyan -NoNewline
    Write-Host $ownershipTag -ForegroundColor Green


    # Apply + validate
    $current = Get-CurrentOwnershipTag
    if (-not [string]::IsNullOrWhiteSpace($current)) {
        if ($current -eq $ownershipTag) {
            Write-Log "Tag already set to desired value; no change." "SUCCESS"
            exit 0
        }
        Write-Log "Current tag is '$current' -> updating to '$ownershipTag'..." "WARN"
    } else {
        Write-Log "Current tag is empty; will set." "WARN"
    }

    Set-OwnershipTag -Tag $ownershipTag -IsWinPE:$isWinPE

    $validated = Get-CurrentOwnershipTag
    if ($validated -eq $ownershipTag) {
        Write-Log "Ownership Tag successfully set to '$validated'." "SUCCESS"
        exit 0
    } else {
        throw "Validation mismatch. Expected '$ownershipTag', got '$validated'."
    }
}
catch {
    Write-Log ("Failure: " + $_.Exception.Message) "ERROR"
    exit 1
}
