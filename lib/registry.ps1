# registry.ps1 - single source of truth for channel metadata.
# Adding a channel means adding one entry here plus its lib/channel_<name>.ps1;
# aliases, dispatch, the channels command and help all read this table.

$script:QuotaChannels = @(
    [pscustomobject]@{
        name    = 'bailian'
        label   = 'Alibaba Bailian / QianWen'
        aliases = @('bailian', 'qianwen', 'qw')
        cli     = 'qianwen'
        rows    = 'Get-BailianRows'
        auth    = 'Get-BailianAuthInfo'
        login   = @('auth', 'login')
    },
    [pscustomobject]@{
        name    = 'tencent'
        label   = 'Tencent Cloud TokenHub'
        aliases = @('tencent', 'tc', 'thcli')
        cli     = 'thcli'
        rows    = 'Get-TencentRows'
        auth    = 'Get-TencentAuthInfo'
        login   = @('auth', 'login')
    },
    [pscustomobject]@{
        name    = 'volcengine'
        label   = 'Volcengine ARK'
        aliases = @('volcengine', 'volc', 'ark')
        cli     = 'arkcli'
        rows    = 'Get-VolcengineRows'
        auth    = 'Get-VolcengineAuthInfo'
        login   = @('auth', 'login', 'volc-sso')
    }
)

function Get-QuotaChannelRegistry { return $script:QuotaChannels }

# Human-readable form of a channel's interactive login command. Only the
# double-click launcher executes this; the CLI itself just reports remedies.
function Get-QuotaLoginCommandText($Entry) {
    if (-not $Entry) { return '' }
    $login = @()
    if ($Entry.PSObject.Properties['login']) { $login = @($Entry.login) }
    if ($login.Count -eq 0) { return '' }
    return (@($Entry.cli) + $login) -join ' '
}

function Get-QuotaChannelNames {
    return @($script:QuotaChannels | ForEach-Object { $_.name })
}

# Resolve one alias ("qw", "ark", ...) to its registry entry; $null if unknown.
function Resolve-QuotaChannelAlias([string]$Alias) {
    if (-not $Alias) { return $null }
    $a = $Alias.Trim().ToLowerInvariant()
    foreach ($ch in $script:QuotaChannels) {
        if ($ch.aliases -contains $a) { return $ch }
    }
    return $null
}
