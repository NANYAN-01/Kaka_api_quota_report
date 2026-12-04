# normalize.ps1 - canonical unit / vendor / date values shared by all channels.
# Raw platform values are kept in raw_unit; unit is the canonical vocabulary.
# Sourced by quota.ps1 after common.ps1.

# Canonical units. Keep this list small and stable - it is part of the schema.
$script:UnitAliases = @{
    'token'      = 'tokens'
    'tokens'     = 'tokens'
    'image'      = 'images'
    'images'     = 'images'
    'character'  = 'characters'
    'characters' = 'characters'
    'char'       = 'characters'
    'second'     = 'seconds'
    'seconds'    = 'seconds'
    'sec'        = 'seconds'
    # Tencent bills some models in credits; 积分 is the Chinese label.
    [string]([char]0x79EF + [char]0x5206) = 'credits'
    'credit'     = 'credits'
    'credits'    = 'credits'
    'point'      = 'credits'
    'points'     = 'credits'
    'request'    = 'requests'
    'requests'   = 'requests'
}

function ConvertTo-QuotaUnit([string]$Unit) {
    if (-not $Unit) { return '' }
    $key = $Unit.Trim().ToLowerInvariant()
    if ($script:UnitAliases.ContainsKey($key)) { return $script:UnitAliases[$key] }
    return $Unit.Trim()
}

# Canonical vendor names. Platforms mix Chinese and English labels for the
# same company, so everything is mapped to one English spelling.
$script:VendorAliases = @{
    'bytedance'   = 'ByteDance'
    [string]([char]0x5B57 + [char]0x8282 + [char]0x8DF3 + [char]0x52A8) = 'ByteDance'  # 字节跳动
    'deepseek'    = 'DeepSeek'
    'zhipu'       = 'Zhipu AI'
    'zhipu ai'    = 'Zhipu AI'
    [string]([char]0x667A + [char]0x8C31 + 'AI') = 'Zhipu AI'                          # 智谱AI
    [string]([char]0x667A + [char]0x8C31 + ' AI') = 'Zhipu AI'                         # 智谱 AI
    'kimi'        = 'Moonshot AI'
    'moonshot'    = 'Moonshot AI'
    'moonshot ai' = 'Moonshot AI'
    [string]([char]0x6708 + [char]0x4E4B + [char]0x6697 + [char]0x9762) = 'Moonshot AI' # 月之暗面
    'minimax'     = 'MiniMax'
    [string]([char]0x6DF7 + [char]0x5143) = 'Tencent Hunyuan'                          # 混元
    'hunyuan'     = 'Tencent Hunyuan'
    'tencent hunyuan' = 'Tencent Hunyuan'
    [string]([char]0x4F18 + [char]0x56FE) = 'Tencent Youtu'                            # 优图
    [string]([char]0x9636 + [char]0x8DC3 + [char]0x661F + [char]0x8FB0) = 'StepFun'    # 阶跃星辰
    'stepfun'     = 'StepFun'
    'xiaomi mimo' = 'Xiaomi'
    'xiaomi'      = 'Xiaomi'
    'alibaba'     = 'Alibaba'
    [string]([char]0x963F + [char]0x91CC) = 'Alibaba'                                  # 阿里
    [string]([char]0x901A + [char]0x4E49) = 'Alibaba'                                  # 通义
    'kinfra'      = 'Kinfra'
    'miora'       = 'Miora'
}

# Fallback when the platform does not report a vendor (Bailian rows are all
# empty today): infer from the model id prefix. Best-effort, never guessed
# for unknown prefixes - those stay "Unknown".
$script:VendorRules = @(
    @{ Pattern = '^(qwen|tongyi|sambert|paraformer|fun-?asr|cosyvoice|wanx|wan2|happyhorse)'; Vendor = 'Alibaba' },
    @{ Pattern = '^deepseek';    Vendor = 'DeepSeek' },
    @{ Pattern = '^(glm|chatglm)'; Vendor = 'Zhipu AI' },
    @{ Pattern = '^(kimi|moonshot)'; Vendor = 'Moonshot AI' },
    @{ Pattern = '^minimax';     Vendor = 'MiniMax' },
    @{ Pattern = '^(doubao|seed)'; Vendor = 'ByteDance' },
    @{ Pattern = '^hunyuan';     Vendor = 'Tencent Hunyuan' },
    @{ Pattern = '^(yt-|youtu)'; Vendor = 'Tencent Youtu' },
    @{ Pattern = '^step';        Vendor = 'StepFun' },
    @{ Pattern = '^mimo';        Vendor = 'Xiaomi' },
    @{ Pattern = '^ernie';       Vendor = 'Baidu' },
    @{ Pattern = '^llama';       Vendor = 'Meta' },
    @{ Pattern = '^mistral';     Vendor = 'Mistral AI' }
)

function Get-QuotaVendor([string]$Vendor, [string]$ModelId) {
    $v = ''
    if ($Vendor) { $v = ($Vendor -replace '\s+', ' ').Trim() }
    if ($v) {
        if ($script:VendorAliases.ContainsKey($v)) { return $script:VendorAliases[$v] }
        return $v
    }
    $id = ''
    if ($ModelId) { $id = $ModelId.ToLowerInvariant() }
    if ($id) {
        foreach ($rule in $script:VendorRules) {
            if ($id -match $rule.Pattern) { return $rule.Vendor }
        }
    }
    return 'Unknown'
}

# Normalize a platform timestamp/date to YYYY-MM-DD without throwing on
# short or malformed values (the old Substring(0,10) calls crashed on them).
function ConvertTo-QuotaDate([string]$Value) {
    if (-not $Value) { return '' }
    $v = $Value.Trim()
    if ($v -match '^(\d{4})-(\d{2})-(\d{2})') { return $Matches[1] + '-' + $Matches[2] + '-' + $Matches[3] }
    if ($v -match '^(\d{4})[/.](\d{1,2})[/.](\d{1,2})') {
        return $Matches[1] + '-' + $Matches[2].PadLeft(2, '0') + '-' + $Matches[3].PadLeft(2, '0')
    }
    return ''
}

# Upgrade a row read from an older snapshot to the current schema, so
# --offline output has the same shape and vocabulary as a live run.
# Kept best-effort and idempotent.
function ConvertTo-CurrentQuotaRow($Row) {
    if (-not $Row) { return $Row }
    if ($Row -is [System.Array]) { return $Row }
    $props = $Row.PSObject.Properties

    if (-not $props['raw_unit']) {
        $Row | Add-Member -NotePropertyName raw_unit -NotePropertyValue ([string]$Row.unit) -Force
    }
    if (-not $props['unit']) {
        # Rows that never carried a unit (or hand-edited snapshots) cannot be
        # assigned one: setting a missing NoteProperty throws "找不到属性 unit"
        # and used to kill the whole snapshot save.
        $Row | Add-Member -NotePropertyName unit -NotePropertyValue '' -Force
    }
    if (-not $props['reset_at']) {
        $Row | Add-Member -NotePropertyName reset_at -NotePropertyValue '' -Force
    }
    if (-not $props['expire_at']) {
        $Row | Add-Member -NotePropertyName expire_at -NotePropertyValue '' -Force
    }

    # Bailian's old expire_at actually held resetDate; move it back.
    if ($Row.channel -eq 'bailian' -and -not $Row.reset_at -and $Row.expire_at) {
        $Row.reset_at = [string]$Row.expire_at
        $Row.expire_at = ''
    }
    $Row.unit = ConvertTo-QuotaUnit ([string]$Row.raw_unit)
    if (-not $Row.raw_unit) { $Row.raw_unit = [string]$Row.unit }

    # Tencent's model id is the callable id; older rows left this empty.
    if ($Row.channel -eq 'tencent' -and -not $Row.callable_id) {
        $Row | Add-Member -NotePropertyName callable_id -NotePropertyValue ([string]$Row.model_id) -Force
    }
    if (-not $Row.vendor) { $Row.vendor = Get-QuotaVendor '' ([string]$Row.model_id) }
    else { $Row.vendor = Get-QuotaVendor ([string]$Row.vendor) ([string]$Row.model_id) }
    return $Row
}

