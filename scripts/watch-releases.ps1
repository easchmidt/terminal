<#
  Release watcher for the Terminal site (run by .github/workflows/watch.yml).

  GitHub's scheduler starts timed workflows hours late, so instead of relying
  on it to refresh at release time, this script stays running through the
  release window and checks every couple of minutes whether today's scheduled
  releases are out:
    - FRED: each series in a release dated today (from the site's own release
      calendar) whose FRED "last updated" date is today but whose live
      publication date on the site isn't yet.
    - Finviz: today's high-impact releases that now have an actual value the
      site doesn't show yet (needs FINVIZ_API_TOKEN).
  When something new is out, it starts the "Refresh data and deploy" workflow
  (deploy.yml), which takes about 2-3 minutes. It exits once everything due
  today is on the site, at 6:30 PM ET, or before the job's time limit (then it
  starts a fresh copy of itself to carry on).

  Needs FRED_API_KEY, GH_TOKEN (the workflow's token, allowed to start
  workflows), GITHUB_REPOSITORY and SITE_URL. Dot-source it to load the
  functions without running the loop (used for testing).
#>
[CmdletBinding()]
param(
  [string]$SiteUrl = $env:SITE_URL,
  [int]$MaxMinutes = 340,        # the job allows 355; hand over to a new run before that
  [int]$PollSeconds = 120,
  [int]$DispatchGapMinutes = 8   # a refresh takes 2-3 minutes; don't start another before it lands
)
$ErrorActionPreference = 'Stop'
$inv = [Globalization.CultureInfo]::InvariantCulture
$CurlExe = if ($env:OS -eq 'Windows_NT') { 'curl.exe' } else { 'curl' }
$WindowStart = [TimeSpan]'08:20'   # first scheduled releases are at 8:30 ET
$WindowEnd = [TimeSpan]'18:30'     # last Fed releases are around 4:30 PM ET

function Get-Text([string]$Url) {
  $f = [IO.Path]::GetTempFileName()
  try {
    $code = & $CurlExe -sSL --http1.1 --connect-timeout 20 --max-time 60 --retry 2 --retry-delay 5 --retry-all-errors `
      -A 'Mozilla/5.0 (compatible; fed-watch/1.0)' -o $f -w '%{http_code}' $Url
    if ($LASTEXITCODE -ne 0 -or $code -ne '200') {
      $safe = $Url -replace '(api_key|auth)=[^&]+', '$1=***'   # never print keys
      throw "Download failed: HTTP $code (curl exit $LASTEXITCODE) for $safe"
    }
    return [IO.File]::ReadAllText($f)
  } finally { Remove-Item $f -ErrorAction SilentlyContinue }
}

function Get-EasternNow {
  foreach ($tzId in 'America/New_York', 'Eastern Standard Time') {
    try { return [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId([DateTime]::UtcNow, $tzId) } catch { }
  }
  throw 'Eastern time zone not found'
}

# The data the live site is serving (window.WARSH_DATA in data/data.js).
function Get-LiveData([string]$Url) {
  $txt = Get-Text "$($Url.TrimEnd('/'))/data/data.js?nocache=$([guid]::NewGuid().ToString('N'))"
  if ($txt -notmatch 'window\.WARSH_DATA = (\{.*\});') { throw 'Live data.js not recognized' }
  return ($Matches[1] | ConvertFrom-Json)
}

# FRED series in releases dated today. Daily market releases (yields, spreads,
# VIX) are left out, as is the FOMC entry: its decision is caught through
# Finviz, and FRED updates the target-rate series every day anyway.
function Get-DueSeries($Live, [string]$Today) {
  $ids = New-Object System.Collections.Generic.List[string]
  # The site records a publication date only for non-daily series; a daily one
  # (e.g. the dollar index, released weekly) could never show as "on the site".
  $tracked = @(if ($Live.updated) { $Live.updated.PSObject.Properties.Name })
  foreach ($r in @($Live.calendar)) {
    if ($null -eq $r -or [string]$r.name -match 'FOMC') { continue }
    $dates = @($r.dates | ForEach-Object { [string]$_ } | Sort-Object)
    if ($dates -notcontains $Today) { continue }
    if ($dates.Count -ge 5 -and ([datetime]::ParseExact($dates[4], 'yyyy-MM-dd', $inv) - [datetime]::ParseExact($dates[0], 'yyyy-MM-dd', $inv)).Days -le 8) { continue }
    foreach ($id in @($r.series)) {
      # Only series whose publication date the site records (BEA breadth and
      # Cleveland median PCE come along with the PCE refresh).
      if ($tracked -notcontains [string]$id) { continue }
      if (-not $ids.Contains([string]$id)) { $ids.Add([string]$id) }
    }
  }
  return , $ids
}

# Date FRED last updated a series (its Central-time date), or $null.
function Get-FredLastUpdated([string]$Id) {
  $j = (Get-Text "https://api.stlouisfed.org/fred/series?series_id=$Id&file_type=json&api_key=$($env:FRED_API_KEY)") | ConvertFrom-Json
  $lu = [string](@($j.seriess)[0].last_updated)
  if ($lu -match '^\d{4}-\d{2}-\d{2}') { return $Matches[0] }
  return $null
}

# Today's high-impact Finviz releases that carry numbers (skips speeches).
function Get-FinvizToday([string]$Today) {
  $csv = Get-Text "https://elite.finviz.com/export/calendar/economic?dateFrom=$Today&dateTo=$Today&auth=$($env:FINVIZ_API_TOKEN)"
  $csv = $csv.TrimStart([char]0xFEFF)
  if (-not $csv.StartsWith('Event,')) { throw 'Unexpected Finviz response (not the calendar CSV)' }
  $rows = New-Object System.Collections.Generic.List[object]
  foreach ($row in ($csv | ConvertFrom-Csv)) {
    if ([string]$row.Impact -ne '3' -or [string]$row.Date -ne $Today) { continue }
    if (-not $row.Expected -and -not $row.Prior -and -not $row.Actual) { continue }
    $rows.Add($row)
  }
  return , $rows
}

# What's out but not on the site yet (New) and what's still to come today (Waiting).
#   $FredUpdated: series id -> FRED last-updated date, for the due series.
function Get-Decision($Live, $Due, $FredUpdated, $Finviz, [datetime]$NowEt) {
  $today = $NowEt.ToString('yyyy-MM-dd')
  $new = New-Object System.Collections.Generic.List[string]
  $waiting = New-Object System.Collections.Generic.List[string]
  foreach ($id in $Due) {
    $onSite = $Live.updated -and [string]$Live.updated.$id -eq $today
    if ($onSite) { continue }
    if ([string]$FredUpdated[$id] -eq $today) { $new.Add("FRED $id") } else { $waiting.Add("FRED $id") }
  }
  foreach ($f in $Finviz) {
    $shown = @($Live.readings) | Where-Object { $_ -and $_.event -eq $f.Event -and $_.date -eq $f.Date -and $_.actual }
    if ($shown) { continue }
    if ($f.Actual) { $new.Add("Finviz $($f.Event)"); continue }
    # Not out yet: keep waiting until 90 minutes past its scheduled time.
    $due = [datetime]::MinValue
    if (-not [datetime]::TryParseExact("$($f.Date) $($f.Time)", 'yyyy-MM-dd HH:mm', $inv, [Globalization.DateTimeStyles]::None, [ref]$due)) { continue }
    if ($NowEt -lt $due.AddMinutes(90)) { $waiting.Add("Finviz $($f.Event) ($($f.Time) ET)") }
  }
  return [pscustomobject]@{ New = $new; Waiting = $waiting }
}

function Start-Workflow([string]$File) {
  & gh workflow run $File --ref main --repo $env:GITHUB_REPOSITORY
  if ($LASTEXITCODE -ne 0) { throw "Could not start $File" }
}

if ($MyInvocation.InvocationName -eq '.') { return }   # dot-sourced: functions only

# ---------------------------------------------------------------- main loop
if (-not $env:FRED_API_KEY) { throw 'FRED_API_KEY is not set' }
if (-not $SiteUrl) { throw 'SITE_URL is not set' }
$clock = [Diagnostics.Stopwatch]::StartNew()
$lastDispatch = $null
$tries = @{}   # item -> refreshes started for it; give up after 3 (e.g. a source the refresh can't reach)
while ($true) {
  $nowEt = Get-EasternNow
  $today = $nowEt.ToString('yyyy-MM-dd')
  if ($nowEt.DayOfWeek -in 'Saturday', 'Sunday') { Write-Host 'Weekend: nothing to watch.'; break }
  if ($nowEt.TimeOfDay -ge $WindowEnd) { Write-Host 'Release window is over for today.'; break }

  $live = Get-LiveData $SiteUrl
  $due = Get-DueSeries $live $today
  $finviz = @()
  if ($env:FINVIZ_API_TOKEN) {
    try { $finviz = Get-FinvizToday $today } catch { Write-Host "::warning title=watch-finviz::$($_.Exception.Message)" }
  }
  if ($due.Count -eq 0 -and $finviz.Count -eq 0) { Write-Host "No scheduled releases today ($today)."; break }

  if ($nowEt.TimeOfDay -lt $WindowStart) {
    # Started early: wait for the release window (or hand over at the time limit).
    $sleep = [math]::Min(($WindowStart - $nowEt.TimeOfDay).TotalSeconds, $MaxMinutes * 60 - $clock.Elapsed.TotalSeconds)
    if ($sleep -le 0) { Write-Host 'Time limit reached before the release window; starting a new watcher.'; Start-Workflow 'watch.yml'; break }
    Write-Host ("{0:HH:mm} ET: {1} series and {2} Finviz releases due today; waiting {3:n0} min for the release window." -f $nowEt, $due.Count, $finviz.Count, ($sleep / 60))
    Start-Sleep -Seconds ([int]$sleep)
    continue
  }

  $fredUpdated = @{}
  foreach ($id in $due) {
    if ($live.updated -and [string]$live.updated.$id -eq $today) { continue }   # already on the site
    try { $fredUpdated[$id] = Get-FredLastUpdated $id } catch { Write-Host "::warning title=watch-fred::$id $($_.Exception.Message)" }
  }
  $d = Get-Decision $live $due $fredUpdated $finviz $nowEt
  $stuck = @($d.New | Where-Object { $tries[$_] -ge 3 })
  if ($stuck.Count) { Write-Host "::warning title=watch::Still not on the site after 3 refreshes: $($stuck -join ', ')" }
  $d.New = @($d.New | Where-Object { $tries[$_] -lt 3 })
  Write-Host ("{0:HH:mm} ET  new: {1}  waiting: {2}" -f $nowEt, ($(if ($d.New.Count) { $d.New -join ', ' } else { '-' })), ($(if ($d.Waiting.Count) { $d.Waiting -join ', ' } else { '-' })))

  if ($d.New.Count -gt 0 -and ($null -eq $lastDispatch -or $clock.Elapsed - $lastDispatch -ge [TimeSpan]::FromMinutes($DispatchGapMinutes))) {
    Write-Host 'Starting "Refresh data and deploy".'
    Start-Workflow 'deploy.yml'
    $lastDispatch = $clock.Elapsed
    foreach ($n in $d.New) { $tries[$n] = 1 + [int]$tries[$n] }
  }
  if ($d.New.Count -eq 0 -and $d.Waiting.Count -eq 0) { Write-Host "Everything due today is on the site."; break }
  if ($clock.Elapsed.TotalMinutes -ge $MaxMinutes) { Write-Host 'Time limit reached; starting a new watcher.'; Start-Workflow 'watch.yml'; break }
  Start-Sleep -Seconds $PollSeconds
}
