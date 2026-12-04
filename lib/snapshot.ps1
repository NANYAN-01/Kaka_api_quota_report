# snapshot.ps1 - snapshot persistence, per-channel merge and coverage view.
# Sourced by quota.ps1 after common.ps1.
#
# The snapshot is a per-channel cache: a live run refreshes only the channels
# that succeeded, every other channel keeps its last-known-good rows. That is
# what makes --offline honest when one channel's auth expired.

function Get-QuotaSnapshotPath {
    return (Join-Path (Get-QuotaReportDir) 'quota_snapshot.json')
}

function Get-QuotaAgeHours([string]$Iso) {
    if (-not $Iso) { return [double]::MaxValue }
    try {
        $dt = [DateTimeOffset]::Parse($Iso, [Globalization.CultureInfo]::InvariantCulture)
        $h = ([DateTimeOffset]::UtcNow - $dt.ToUniversalTime()).TotalHours
        if ($h -lt 0) { return 0 }
        return $h
    } catch { return [double]::MaxValue }
}

function Read-QuotaSnapshot([string]$Path) {
    # Supports snapshot schema 1 (no channel_meta) and 2. Schema 1 timestamps
    # are approximated with generated_at, which is the best information it has.
    # A missing file is the normal state on a first run (and in every fresh
    # test temp dir) - not worth an alarming "read failed" log line.
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $snap = $null
    try {
        $snap = (Get-Content -LiteralPath $Path -Raw -Encoding UTF8) | ConvertFrom-Json
    } catch {
        Write-QuotaLog "snapshot read failed: $_"
        return $null
    }
    if (-not $snap) { return $null }

    $meta = @{}
    if ($snap.PSObject.Properties['channel_meta'] -and $snap.channel_meta) {
        foreach ($p in $snap.channel_meta.PSObject.Properties) {
            $meta[$p.Name] = @{
                fetched_at = [string]$p.Value.fetched_at
                rows       = $p.Value.rows
            }
        }
    }
    # Older runs could nest a whole channel's rows as one item (a bug that
    # serialized arrays into the snapshot); flatten one level defensively.
    $items = @()
    foreach ($it in @($snap.items)) {
        if ($it -is [System.Array]) { $items += @($it) } else { $items += $it }
    }
    foreach ($it in $items) {
        if (-not $it.channel) { continue }
        [void](ConvertTo-CurrentQuotaRow $it)
        if (-not $meta.ContainsKey($it.channel)) {
            $meta[$it.channel] = @{ fetched_at = [string]$snap.generated_at; rows = $null }
        }
    }
    return [pscustomobject]@{
        items        = @($items)
        meta         = $meta
        generated_at = [string]$snap.generated_at
    }
}

function Save-QuotaSnapshot {
    param(
        [string]$Path,
        [object[]]$NewRows,
        [string[]]$OkChannels,
        [int]$SchemaVersion = 0
    )
    if ($SchemaVersion -le 0) { $SchemaVersion = $script:QuotaSchemaVersion }
    try {
        $oldRows = @()
        $oldMeta = @{}
        $prev = Read-QuotaSnapshot $Path
        if ($prev) {
            $oldRows = @($prev.items | Where-Object { $OkChannels -notcontains $_.channel })
            foreach ($k in $prev.meta.Keys) {
                if ($OkChannels -notcontains $k) { $oldMeta[$k] = $prev.meta[$k] }
            }
        }
        $all = @($oldRows) + @($NewRows)

        $now = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        $metaOut = [ordered]@{}
        foreach ($k in $oldMeta.Keys) {
            $metaOut[$k] = [pscustomobject][ordered]@{
                fetched_at = $oldMeta[$k].fetched_at
                rows       = $oldMeta[$k].rows
            }
        }
        foreach ($c in @($OkChannels | Select-Object -Unique)) {
            $metaOut[$c] = [pscustomobject][ordered]@{
                fetched_at = $now
                rows       = @($NewRows | Where-Object { $_.channel -eq $c }).Count
            }
        }

        $covered = @($all | ForEach-Object { $_.channel } | Select-Object -Unique)
        $env = [pscustomobject][ordered]@{
            schema_version = $SchemaVersion
            generated_at   = $now
            offline        = $false
            channels       = $covered
            refreshed      = @($OkChannels | Select-Object -Unique)
            channel_meta   = [pscustomobject]$metaOut
            errors         = @()
            item_count     = $all.Count
            items          = @($all)
        }
        # -Compress: this file is rewritten on every live run and nothing reads
        # it by eye, so 4x smaller beats pretty printing.
        Write-QuotaTextFile -Path $Path -Text ($env | ConvertTo-Json -Depth 8 -Compress)
    } catch {
        Write-QuotaLog "snapshot save failed: $_"
    }
}

# Coverage view shared by the live and the offline path.
# covered = requested channels with rows or a meta entry; stale = covered
# channels whose data is older than $StaleHours.
function New-QuotaChannelView {
    param(
        [object[]]$Items,
        $Meta,
        [string[]]$Requested,
        [int]$StaleHours = 0
    )
    if ($StaleHours -le 0) { $StaleHours = Get-QuotaStaleHours }
    $covered = @()
    $metaOut = [ordered]@{}
    $stale = @()
    foreach ($c in $Requested) {
        $rows = @($Items | Where-Object { $_.channel -eq $c })
        $inMeta = ($null -ne $Meta -and $Meta.ContainsKey($c))
        # A channel that was fetched but returned zero rows is covered, not
        # missing - "missing" means the snapshot has never seen it.
        if ($rows.Count -eq 0 -and -not $inMeta) { continue }
        $covered += $c

        $fetchedAt = ''
        $rowCount = $rows.Count
        if ($inMeta) {
            $fetchedAt = [string]$Meta[$c].fetched_at
            if ($null -ne $Meta[$c].rows) { $rowCount = [int]$Meta[$c].rows }
        }
        $age = Get-QuotaAgeHours $fetchedAt
        $isStale = ($age -gt $StaleHours)
        if ($isStale) { $stale += $c }
        $ageOut = $null
        if ($age -ne [double]::MaxValue) { $ageOut = [math]::Round($age, 1) }
        $metaOut[$c] = [pscustomobject][ordered]@{
            fetched_at = $fetchedAt
            rows       = $rowCount
            age_hours  = $ageOut
            stale      = $isStale
        }
    }
    $missing = @($Requested | Where-Object { $covered -notcontains $_ })
    return [pscustomobject]@{
        covered = @($covered)
        missing = @($missing)
        stale   = @($stale)
        meta    = [pscustomobject]$metaOut
    }
}
