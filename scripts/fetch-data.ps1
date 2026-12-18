<#
  Builds data/data.js for the Warsh dashboard.

  Sources (all public):
    - FRED (St. Louis Fed): the official API when FRED_API_KEY is set, which
      also supplies the release calendar; otherwise the graph CSV endpoint
    - Cleveland Fed median PCE history CSV
    - BEA NIPA underlying detail workbook (Table 2.4.4U, monthly) for the
      "breadth" metric: share of PCE components with inflation above 3%.
    - Cboe daily options statistics and Finviz Elite screener counts for the
      Fear & Greed gauge (scripts/sentiment.ps1)

  Runs on Windows PowerShell 5.1 and PowerShell 7 (GitHub Actions ubuntu runners).
#>
[CmdletBinding()]
param(
  [string]$OutFile,               # default: data/data.js next to scripts/
  [string]$Start = '2014-01-01'   # keep a year before the earliest display date for % changes
)
$ErrorActionPreference = 'Stop'
# Set here, not as a param default: Windows PowerShell 5.1 leaves $PSScriptRoot empty there.
if (-not $OutFile) { $OutFile = Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'data') 'data.js' }
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$UA = 'Mozilla/5.0 (compatible; warsh-dashboard/1.0)'
$inv = [Globalization.CultureInfo]::InvariantCulture

# curl is used instead of Invoke-WebRequest: FRED's CDN stalls .NET's HTTP client.
# (In Windows PowerShell 'curl' is an alias for Invoke-WebRequest, so call curl.exe there.)
$CurlExe = if ($env:OS -eq 'Windows_NT') { 'curl.exe' } else { 'curl' }
function Save-Url([string]$Url, [string]$Path) {
  $code = & $CurlExe -sSL --http1.1 --connect-timeout 20 --max-time 120 --retry 2 --retry-delay 5 --retry-all-errors -A $UA -o $Path -w '%{http_code}' $Url
  if ($LASTEXITCODE -ne 0 -or $code -ne '200') {
    $snippet = ''
    if (Test-Path $Path) { $snippet = ([IO.File]::ReadAllText($Path) -replace '\s+', ' '); if ($snippet.Length -gt 200) { $snippet = $snippet.Substring(0, 200) } }
    $safeUrl = $Url -replace '(api_key|auth)=[^&]+', '$1=***'   # never print the FRED key or Finviz token
    throw "Download failed: HTTP $code (curl exit $LASTEXITCODE) for $safeUrl :: $snippet"
  }
}
# On GitHub Actions, surface failures as annotations (readable without signing in).
trap {
  if ($env:GITHUB_ACTIONS) { Write-Host ("::error title=fetch-data::" + (($_ | Out-String) -replace '\r?\n', ' ')) }
  break
}
# FRED's API allows 120 requests a minute; a run makes about 100, so keep them
# at least 0.6 s apart.
$script:fredClock = [Diagnostics.Stopwatch]::StartNew()
$script:fredLast = -1000
function Get-Text([string]$Url) {
  if ($Url -like 'https://api.stlouisfed.org/*') {
    $wait = 600 - ($script:fredClock.ElapsedMilliseconds - $script:fredLast)
    if ($wait -gt 0) { Start-Sleep -Milliseconds $wait }
    $script:fredLast = $script:fredClock.ElapsedMilliseconds
  }
  $f = [IO.Path]::GetTempFileName()
  try { Save-Url $Url $f; return [IO.File]::ReadAllText($f) } finally { Remove-Item $f -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- FRED
# id -> 'D' (daily, downsample to weekly), 'W', 'M', 'Q'
$fred = [ordered]@{
  PCEPI = 'M'; PCEPILFE = 'M'; CPIAUCSL = 'M'; CPILFESL = 'M'
  PCETRIM12M159SFRBDAL = 'M'; T5YIFR = 'D'; T5YIE = 'D'; MICH = 'M'
  PALLFNFINDEXM = 'M'; ECIWAG = 'Q'; FRBATLWGT3MMAUMHWGO = 'M'
  Y033RX1Q020SBEA = 'Q'; Y001RX1Q020SBEA = 'Q'; PCEC96 = 'M'; LB0000031Q020SBEA = 'Q'; CP = 'Q'
  UNRATE = 'M'; IC4WSA = 'W'; PAYEMS = 'M'
  BAMLC0A0CM = 'D'; BAMLH0A0HYM2 = 'D'; DRTSCILM = 'Q'; VIXCLS = 'D'; DTWEXBGS = 'D'
  DGS2 = 'D'; DGS10 = 'D'; DFEDTARU = 'D'; DFEDTARL = 'D'; MORTGAGE30US = 'W'
  WALCL = 'W'; BOGMBASE = 'M'; M2SL = 'M'
}

function ConvertFrom-FredCsv([string]$csv) {
  $out = New-Object System.Collections.Generic.List[object]
  foreach ($line in ($csv -split "`r?`n" | Select-Object -Skip 1)) {
    if (-not $line) { continue }
    $p = $line.Split(',')
    if ($p.Count -lt 2 -or $p[1] -eq '.' -or $p[1] -eq '') { continue }
    $out.Add(@($p[0], [double]::Parse($p[1], $inv)))
  }
  return , $out
}

# Keep the last observation of each ISO week (Friday-anchored key).
function Compress-Weekly($obs) {
  $byWeek = [ordered]@{}
  foreach ($o in $obs) {
    $d = [datetime]::ParseExact($o[0], 'yyyy-MM-dd', $inv)
    $key = $d.AddDays((5 - [int]$d.DayOfWeek + 7) % 7).ToString('yyyy-MM-dd')
    $byWeek[$key] = $o
  }
  $out = New-Object System.Collections.Generic.List[object]
  foreach ($v in $byWeek.Values) { $out.Add($v) }
  return , $out
}

# With FRED_API_KEY set (a free key; stored as a GitHub Actions secret), use the
# official API, which is meant for automated access. Without one, fall back to
# the public graph CSV endpoint, which works from home connections but stalls
# requests from cloud/CI IP ranges.
$FredKey = $env:FRED_API_KEY
function Get-FredObs([string]$id) {
  if ($FredKey) {
    $j = (Get-Text "https://api.stlouisfed.org/fred/series/observations?series_id=$id&observation_start=$Start&file_type=json&api_key=$FredKey") | ConvertFrom-Json
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($o in $j.observations) { if ($o.value -ne '.' -and $o.value -ne '') { $out.Add(@([string]$o.date, [double]::Parse($o.value, $inv))) } }
    return , $out
  }
  return , (ConvertFrom-FredCsv (Get-Text "https://fred.stlouisfed.org/graph/fredgraph.csv?id=$id&cosd=$Start"))
}

$series = [ordered]@{}
$daily = @{}               # daily observations of the 'D' series, for the Fear & Greed gauge
$updated = [ordered]@{}   # series id -> 'yyyy-MM-dd' its latest reading was published
Write-Host ('FRED source: ' + $(if ($FredKey) { 'API' } else { 'graph CSV' }))
foreach ($id in $fred.Keys) {
  Write-Host "FRED $id"
  $obs = Get-FredObs $id
  if ($fred[$id] -eq 'D') { $daily[$id] = $obs; $obs = Compress-Weekly $obs }
  # Rebuild as plain arrays without the pipeline: PowerShell 5.1 wraps piped
  # arrays in PSObjects, which ConvertTo-Json renders as {value,Count}.
  $clean = New-Object System.Collections.Generic.List[object]
  foreach ($o in $obs) { if ($o[0] -ge $Start) { $clean.Add([object[]]@([string]$o[0], [double]$o[1])) } }
  if ($clean.Count -eq 0) { throw "No observations for $id" }
  $series[$id] = $clean
  # When FRED last updated the series, i.e. the date its latest reading was
  # published (in Central time, e.g. "2026-11-25 07:52:13-06"). Skipped for
  # daily market series, where a publication date isn't meaningful.
  if ($FredKey -and $fred[$id] -ne 'D') {
    try {
      $meta = ((Get-Text "https://api.stlouisfed.org/fred/series?series_id=$id&file_type=json&api_key=$FredKey") | ConvertFrom-Json).seriess
      $lu = [string](@($meta)[0].last_updated)
      if ($lu -match '^\d{4}-\d{2}-\d{2}') { $updated[$id] = $Matches[0] }
    } catch {
      if ($env:GITHUB_ACTIONS) { Write-Host "::warning title=release-date::$id $($_.Exception.Message)" } else { Write-Warning "Release date skipped for ${id}: $($_.Exception.Message)" }
    }
  }
}

# ---------------------------------------------------------------- latest FOMC decision
# FRED posts the target range only once the new range is in effect (the day
# after a decision) and a day behind, so read the decision straight from the
# Fed's latest FOMC statement and add it when FRED doesn't have it yet.
function ConvertFrom-FedFraction([string]$s) {
  # "4", "4-1/4", "3-3/4", "1/4"
  if ($s -match '^(\d+)(?:-(\d)/(\d))?$') { $v = [double]$Matches[1]; if ($Matches[2]) { $v += [double]$Matches[2] / [double]$Matches[3] }; return $v }
  if ($s -match '^(\d)/(\d)$') { return [double]$Matches[1] / [double]$Matches[2] }
  throw "Unreadable rate '$s'"
}
$fomcDecision = $null
try {
  $feed = Get-Text 'https://www.federalreserve.gov/feeds/press_monetary.xml'
  $link = $null
  foreach ($m in [regex]::Matches($feed, '<item>(.*?)</item>', 'Singleline')) {
    if ($m.Groups[1].Value -match '<title>[^<]*FOMC statement[^<]*</title>' -and $m.Groups[1].Value -match '(https://www\.federalreserve\.gov/newsevents/pressreleases/monetary(\d{8})a\.htm)') {
      $link = $Matches[1]; $ymd = $Matches[2]; break
    }
  }
  if (-not $link) { throw 'No FOMC statement in the Fed press feed' }
  # Strip tags first: a -replace inside a method call would split on its comma.
  $plain = ((Get-Text $link) -replace '<[^>]+>', ' ') -replace '\s+', ' '
  $text = [Net.WebUtility]::HtmlDecode($plain)
  $rx = 'decided to (raise|lower|maintain|reduce|increase)[^.]*?target range for the federal funds rate[^.]*?(?:to|at) ([\d/\-]+) to ([\d/\-]+) percent'
  if ($text -notmatch $rx) { throw "No target-range sentence in $link" }
  $verb = $Matches[1]; $lo = ConvertFrom-FedFraction $Matches[2]; $hi = ConvertFrom-FedFraction $Matches[3]
  $decided = [datetime]::ParseExact($ymd, 'yyyyMMdd', $inv)
  $effective = $decided.AddDays(1).ToString('yyyy-MM-dd')
  $action = switch -regex ($verb) { 'raise|increase' { 'raised' } 'lower|reduce' { 'cut' } default { 'held' } }
  $fomcDecision = [ordered]@{ date = $decided.ToString('yyyy-MM-dd'); effective = $effective; action = $action; lo = $lo; hi = $hi; url = $link }
  foreach ($pair in @(@('DFEDTARL', $lo), @('DFEDTARU', $hi))) {
    $s = $series[$pair[0]]
    $lastD = [string]$s[$s.Count - 1][0]
    if ($effective -gt $lastD) {
      $s.Add([object[]]@($effective, [double]$pair[1]))
      Write-Host "$($pair[0]): added $effective = $($pair[1]) from the FOMC statement (FRED ends $lastD)"
    }
  }
  Write-Host "Latest FOMC statement: $($fomcDecision.date) $action, $lo-$hi%"
} catch {
  $msg = $_.Exception.Message
  if ($env:GITHUB_ACTIONS) { Write-Host "::warning title=fomc-statement::$msg" } else { Write-Warning "FOMC statement skipped: $msg" }
}

# ---------------------------------------------------------------- Cleveland Fed median PCE
Write-Host 'Cleveland Fed median PCE'
$med = New-Object System.Collections.Generic.List[object]
$medCsv = Get-Text 'https://www.clevelandfed.org/-/media/files/webcharts/medianpce/median-pce-full-history.csv'
foreach ($line in ($medCsv -split "`r?`n" | Select-Object -Skip 1)) {
  $p = $line.Split(',')
  if ($p.Count -lt 3 -or $p[2] -eq 'NaN' -or -not $p[2]) { continue }
  $d = [datetime]::ParseExact($p[0], 'MM/dd/yyyy', $inv).ToString('yyyy-MM-dd')
  if ($d -ge $Start) { $med.Add(@($d, [math]::Round([double]::Parse($p[2], $inv), 3))) }
}
$series['MEDPCE_CLE'] = $med

# ---------------------------------------------------------------- BEA breadth
Write-Host 'BEA Table 2.4.4U (monthly)'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("bea-" + [guid]::NewGuid().ToString('N') + '.xlsx')
Save-Url 'https://apps.bea.gov/national/Release/XLS/Underlying/Section2All_xls.xlsx' $tmp
$zip = [IO.Compression.ZipFile]::OpenRead($tmp)
function Read-Entry([string]$name) {
  $e = $zip.GetEntry($name); if (-not $e) { throw "Missing $name in BEA workbook" }
  $r = New-Object IO.StreamReader($e.Open()); try { [xml]$r.ReadToEnd() } finally { $r.Dispose() }
}
try {
  $wb = Read-Entry 'xl/workbook.xml'
  $rels = Read-Entry 'xl/_rels/workbook.xml.rels'
  $sheet = $wb.workbook.sheets.sheet | Where-Object { $_.name -eq 'U20404-M' }
  if (-not $sheet) { throw 'Sheet U20404-M not found' }
  $rid = $sheet.GetAttribute('id', 'http://schemas.openxmlformats.org/officeDocument/2006/relationships')
  $target = ($rels.Relationships.Relationship | Where-Object { $_.Id -eq $rid }).Target -replace '^/?(xl/)?', ''
  $ss = (Read-Entry 'xl/sharedStrings.xml').sst.si
  $ws = Read-Entry "xl/$target"
} finally { $zip.Dispose(); Remove-Item $tmp -ErrorAction SilentlyContinue }

function ColIndex([string]$ref) {
  $letters = $ref -replace '\d', ''; $n = 0
  foreach ($ch in $letters.ToCharArray()) { $n = $n * 26 + ([int]$ch - 64) }
  return $n
}
$months = @{}      # column index -> 'yyyy-MM-01'
$rows = New-Object System.Collections.Generic.List[object]
foreach ($r in $ws.worksheet.sheetData.row) {
  $cells = @{}
  foreach ($c in $r.c) {
    $v = if ($c.t -eq 's') { $ss[[int]$c.v].InnerText } else { $c.v }
    $cells[(ColIndex $c.r)] = $v
  }
  if ($cells[1] -eq 'Line') {
    foreach ($k in $cells.Keys) { if ($cells[$k] -match '^(\d{4})M(\d{2})$') { $months[$k] = "$($Matches[1])-$($Matches[2])-01" } }
  } elseif ($cells[1] -match '^\d+$' -and $months.Count) {
    $label = [string]$cells[2]
    $rows.Add([pscustomobject]@{ line = [int]$cells[1]; indent = $label.Length - $label.TrimStart().Length; label = $label.Trim(); code = $cells[3]; cells = $cells })
  }
}
if ($months.Count -eq 0 -or $rows.Count -lt 300) { throw "Unexpected BEA layout ($($rows.Count) rows)" }

# Household consumption detail spans from "Goods" down to the line before the
# NPISH block. Leaves are lines whose next line is not indented further.
# "Less: Expenditures in the United States by nonresidents" (an export
# offset) and its children are excluded; NPISH final consumption is kept as
# one component.
$npish = ($rows | Where-Object { $_.label -like 'Final consumption expenditures of nonprofit institutions*' } | Select-Object -First 1)
$goods = ($rows | Where-Object { $_.label -eq 'Goods' } | Select-Object -First 1)
if (-not $npish -or -not $goods) { throw 'Could not locate PCE detail boundaries' }
$detail = @($rows | Where-Object { $_.line -ge $goods.line -and $_.line -lt $npish.line })
$leaves = New-Object System.Collections.Generic.List[object]
$skipIndent = -1
for ($i = 0; $i -lt $detail.Count; $i++) {
  $row = $detail[$i]
  if ($skipIndent -ge 0) { if ($row.indent -gt $skipIndent) { continue } else { $skipIndent = -1 } }
  if ($row.label -like 'Less: Expenditures in the United States by nonresidents*') { $skipIndent = $row.indent; continue }
  $isLeaf = ($i -eq $detail.Count - 1) -or ($detail[$i + 1].indent -le $row.indent)
  if ($isLeaf) { $leaves.Add($row) }
}
$leaves.Add($npish)
Write-Host "Breadth components: $($leaves.Count)"

$monthCols = @($months.Keys | Sort-Object)
function Get-Share([int]$ci, [int]$h) {
  if ($ci - $h -lt 0) { return $null }
  $now = $monthCols[$ci]; $then = $monthCols[$ci - $h]
  $n = 0; $up = 0
  foreach ($lf in $leaves) {
    $a = 0.0; $b = 0.0   # cells may be blank or hold markers like "(NA)" / "---"
    if (-not [double]::TryParse([string]$lf.cells[$now], [Globalization.NumberStyles]::Float, $inv, [ref]$a)) { continue }
    if (-not [double]::TryParse([string]$lf.cells[$then], [Globalization.NumberStyles]::Float, $inv, [ref]$b)) { continue }
    if ($b -le 0 -or $a -le 0) { continue }
    $n++; if ([math]::Pow($a / $b, 12.0 / $h) - 1 -gt 0.03) { $up++ }
  }
  if ($n -lt 100) { return $null }
  return [math]::Round(100.0 * $up / $n, 1)
}
$b12 = New-Object System.Collections.Generic.List[object]
$b6 = New-Object System.Collections.Generic.List[object]
$pre = New-Object System.Collections.Generic.List[double]
for ($ci = 0; $ci -lt $monthCols.Count; $ci++) {
  $d = $months[$monthCols[$ci]]
  if ($d -ge '2000-01-01' -and $d -le '2019-12-01') { $s = Get-Share $ci 12; if ($null -ne $s) { $pre.Add($s) } }
  if ($d -ge $Start) {
    $s12 = Get-Share $ci 12; if ($null -ne $s12) { $b12.Add(@($d, $s12)) }
    $s6 = Get-Share $ci 6; if ($null -ne $s6) { $b6.Add(@($d, $s6)) }
  }
}
$series['BREADTH_12M'] = $b12
$series['BREADTH_6M'] = $b6
$preAvg = [math]::Round(($pre | Measure-Object -Average).Average, 1)

# ---------------------------------------------------------------- release calendar
# Upcoming publication dates for each source, from FRED's release calendar
# (needs the API key). Without a key, the calendar already in data.js is kept.
# A failure here only drops the calendar; it never blocks the data refresh.
$calendar = $null
$today = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
if ($FredKey) {
  Write-Host 'FRED release calendar'
  try {
    $byRelease = [ordered]@{}
    foreach ($id in $fred.Keys) {
      $rels = ((Get-Text "https://api.stlouisfed.org/fred/series/release?series_id=$id&file_type=json&api_key=$FredKey") | ConvertFrom-Json).releases
      if (-not $rels) { continue }
      $rel = @($rels)[0]; $k = [string]$rel.id
      if (-not $byRelease.Contains($k)) {
        $byRelease[$k] = [ordered]@{ id = [int]$rel.id; name = [string]$rel.name; series = New-Object System.Collections.Generic.List[string] }
      }
      $byRelease[$k].series.Add($id)
      # Cleveland median PCE and the BEA breadth measure come out with the PCE report.
      if ($id -eq 'PCEPI') { foreach ($x in 'MEDPCE_CLE', 'BREADTH_12M', 'BREADTH_6M') { $byRelease[$k].series.Add($x) } }
    }
    $calendar = New-Object System.Collections.Generic.List[object]
    foreach ($r in $byRelease.Values) {
      $j = (Get-Text "https://api.stlouisfed.org/fred/release/dates?release_id=$($r.id)&realtime_start=$today&realtime_end=9999-12-31&include_release_dates_with_no_data=true&sort_order=asc&limit=10&file_type=json&api_key=$FredKey") | ConvertFrom-Json
      $dates = New-Object System.Collections.Generic.List[string]
      foreach ($d in $j.release_dates) { if ([string]$d.date -ge $today) { $dates.Add([string]$d.date) } }
      $calendar.Add([pscustomobject][ordered]@{ id = $r.id; name = $r.name; series = [string[]]$r.series.ToArray(); dates = [string[]]$dates.ToArray() })
    }
    Write-Host "Releases: $($calendar.Count)"
  } catch {
    $calendar = $null
    $msg = $_.Exception.Message
    if ($env:GITHUB_ACTIONS) { Write-Host "::warning title=release-calendar::$msg" } else { Write-Warning "Release calendar skipped: $msg" }
  }
}
# The data.js being replaced, parsed once: sections that need a key or can fail
# fall back to what it already holds.
$script:prevData = $null
function Get-PrevData {
  if ($null -eq $script:prevData -and (Test-Path $OutFile)) {
    $txt = [IO.File]::ReadAllText((Resolve-Path $OutFile).Path)
    if ($txt -match 'window\.WARSH_DATA = (\{.*\});') { $script:prevData = $Matches[1] | ConvertFrom-Json }
  }
  return $script:prevData
}
if ($null -eq $calendar) {
  $old = Get-PrevData
  if ($old -and $old.calendar) { $calendar = $old.calendar; Write-Host 'Release calendar: kept from previous data.js' }
}

# FOMC decision dates come from the Fed's meeting calendar. FRED files its
# "FOMC Press Release" under every day (the target-rate series is daily), so
# that entry is replaced. The decision is announced on a meeting's last day.
Write-Host 'FOMC meeting calendar'
$oldFomc = $null
$rest = New-Object System.Collections.Generic.List[object]
# Plain foreach, not @($calendar): PowerShell 7 throws "Argument types do not match" on @() of this list.
if ($null -ne $calendar) { foreach ($r in $calendar) {
  if ($null -eq $r) { continue }
  if ([string]$r.name -match 'FOMC') { if ($r.url) { $oldFomc = $r } } else { $rest.Add($r) }
} }
try {
  $html = Get-Text 'https://www.federalreserve.gov/monetarypolicy/fomccalendars.htm'
  $fomc = New-Object System.Collections.Generic.List[string]
  $found = 0
  # Splitting on a capture group gives: preamble, year, body, year, body, ...
  $parts = [regex]::Split($html, '(\d{4}) FOMC Meetings</a>')
  for ($i = 1; $i + 1 -lt $parts.Count; $i += 2) {
    $year = $parts[$i]
    # Month cell, then that entry's date cell ("27-28" or "8-9*"); entries such
    # as "22 (notation vote)" don't match and are skipped.
    $rx = 'fomc-meeting__month[^>]*>\s*<strong>([^<]+)</strong>(?:(?!fomc-meeting__month).)*?fomc-meeting__date[^>]*>\s*(\d+)-(\d+)\*?\s*<'
    foreach ($m in [regex]::Matches($parts[$i + 1], $rx, 'Singleline')) {
      $mon = ($m.Groups[1].Value -split '/')[-1].Trim()   # "April/May" -> May
      $dt = [datetime]::MinValue
      if ([datetime]::TryParseExact("$mon $($m.Groups[3].Value) $year", [string[]]@('MMMM d yyyy', 'MMM d yyyy'), $inv, [Globalization.DateTimeStyles]::None, [ref]$dt)) {
        $found++
        $s = $dt.ToString('yyyy-MM-dd')
        if ($s -ge $today -and -not $fomc.Contains($s)) { $fomc.Add($s) }
      }
    }
  }
  if ($found -lt 8) { throw "FOMC calendar page layout changed ($found meetings parsed)" }
  $fomc.Sort()
  $rest.Add([ordered]@{ id = 0; name = 'FOMC meeting'; url = 'https://www.federalreserve.gov/monetarypolicy/fomccalendars.htm'
      series = [string[]]@('DFEDTARU', 'DFEDTARL'); dates = [string[]]$fomc.ToArray() })
  Write-Host "FOMC decisions ahead: $($fomc -join ', ')"
} catch {
  if ($oldFomc) { $rest.Add($oldFomc) }
  $msg = $_.Exception.Message
  if ($env:GITHUB_ACTIONS) { Write-Host "::warning title=fomc-calendar::$msg" } else { Write-Warning "FOMC calendar skipped: $msg" }
}
$calendar = $null; if ($rest.Count) { $calendar = $rest }   # no if-expression: it would unroll a 1-item list

# ---------------------------------------------------------------- recent high-impact readings
# Finviz Elite economic calendar export, a CSV with columns
# Event,Date,Time,Impact,For,Actual,Expected,Prior (Impact 3 = high; times ET).
# Needs FINVIZ_API_TOKEN (a GitHub Actions secret). Without it, or if Finviz
# fails, the readings already in data.js are kept.
$readings = $null
$FinvizToken = $env:FINVIZ_API_TOKEN
if ($FinvizToken) {
  Write-Host 'Finviz economic calendar'
  try {
    $from = (Get-Date).ToUniversalTime().AddDays(-35).ToString('yyyy-MM-dd')
    $csv = Get-Text "https://elite.finviz.com/export/calendar/economic?dateFrom=$from&dateTo=$today&auth=$FinvizToken"
    if (-not $csv.TrimStart([char]0xFEFF).StartsWith('Event,')) { throw 'Unexpected Finviz response (not the calendar CSV)' }
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($row in ($csv.TrimStart([char]0xFEFF) | ConvertFrom-Csv)) {
      # High impact only, and only releases with a number (skips speeches).
      if ([string]$row.Impact -ne '3' -or -not $row.Actual) { continue }
      $list.Add([pscustomobject][ordered]@{
          event = [string]$row.Event; date = [string]$row.Date; time = [string]$row.Time; period = [string]$row.For
          actual = [string]$row.Actual; expected = [string]$row.Expected; prior = [string]$row.Prior })
    }
    $readings = New-Object System.Collections.Generic.List[object]   # newest first
    foreach ($r in ($list | Sort-Object -Property @{ Expression = { $_.date + ' ' + $_.time } } -Descending)) { $readings.Add($r) }
    Write-Host "High-impact readings: $($readings.Count)"
  } catch {
    $readings = $null
    $msg = $_.Exception.Message
    if ($env:GITHUB_ACTIONS) { Write-Host "::warning title=finviz-readings::$msg" } else { Write-Warning "Finviz readings skipped: $msg" }
  }
}
if ($updated.Count -eq 0) {   # no API key: keep the publication dates already in data.js
  $old = Get-PrevData
  if ($old -and $old.updated) { $updated = $old.updated; Write-Host 'Release dates: kept from previous data.js' }
}
if ($null -eq $readings) {
  $old = Get-PrevData
  if ($old -and $old.readings) { $readings = $old.readings; Write-Host 'High-impact readings: kept from previous data.js' }
}

# ---------------------------------------------------------------- Fear & Greed gauge
# Terminal's own sentiment gauge (see scripts/sentiment.ps1). If it can't be
# built, the gauge already in data.js is kept.
. (Join-Path $PSScriptRoot 'sentiment.ps1')
$sentiment = $null
try {
  Write-Host 'FRED SP500 (sentiment)'
  $daily['SP500'] = Get-FredObs 'SP500'
  $prevData = Get-PrevData
  $sentiment = Get-Sentiment $daily $(if ($prevData) { $prevData.sentiment } else { $null }) $FinvizToken
} catch {
  $msg = $_.Exception.Message
  if ($env:GITHUB_ACTIONS) { Write-Host "::warning title=sentiment::$msg" } else { Write-Warning "Sentiment skipped: $msg" }
  $prevData = Get-PrevData
  if ($prevData -and $prevData.sentiment) { $sentiment = $prevData.sentiment; Write-Host 'Sentiment: kept from previous data.js' }
}

# ---------------------------------------------------------------- write
$payload = [ordered]@{
  generated = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  breadth   = [ordered]@{ components = $leaves.Count; preAvg12m = $preAvg }
  calendar  = $calendar
  readings  = $readings
  updated   = $updated
  fomc      = $fomcDecision
  sentiment = $sentiment
  series    = $series
}
$json = $payload | ConvertTo-Json -Depth 6 -Compress
$dir = Split-Path $OutFile -Parent
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
[IO.File]::WriteAllText((Resolve-Path $dir).Path + [IO.Path]::DirectorySeparatorChar + (Split-Path $OutFile -Leaf),
  "/* Generated by scripts/fetch-data.ps1 - do not edit */`nwindow.WARSH_DATA = $json;`n", (New-Object Text.UTF8Encoding $false))
Write-Host "Wrote $OutFile ($([math]::Round($json.Length / 1KB)) KB)"
