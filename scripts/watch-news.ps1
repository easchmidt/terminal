<#
  News watcher for Terminal (run by .github/workflows/news.yml).

  GitHub starts timed workflows late and can't run them every few minutes, so
  this script stays running through the news window (7 AM-8 PM ET, weekdays).
  Every 5 minutes it pulls the Finviz news export; when it has headlines the
  live site doesn't, it starts "Refresh data and deploy" with news_only, at
  most once every 15 minutes. Before the job's time limit it starts a fresh
  copy of itself to carry on.

  Needs FINVIZ_API_TOKEN, GH_TOKEN (the workflow's token, allowed to start
  workflows), GITHUB_REPOSITORY and SITE_URL.
#>
[CmdletBinding()]
param(
  [string]$SiteUrl = $env:SITE_URL,
  [int]$MaxMinutes = 340,          # the job allows 355; hand over before that
  [int]$PollMinutes = 5,
  [int]$DispatchGapMinutes = 15
)
$ErrorActionPreference = 'Stop'
$CurlExe = if ($env:OS -eq 'Windows_NT') { 'curl.exe' } else { 'curl' }
$WindowStart = [TimeSpan]'07:00'
$WindowEnd = [TimeSpan]'20:00'

function Get-EasternNow {
  foreach ($tzId in 'America/New_York', 'Eastern Standard Time') {
    try { return [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId([DateTime]::UtcNow, $tzId) } catch { }
  }
  throw 'Eastern time zone not found'
}

# Story ids (URLs) in a news.js file or text.
function Get-NewsIds([string]$Text) {
  if ($Text -notmatch 'window\.TERMINAL_NEWS = (\{.*\});') { return @() }
  return @(($Matches[1] | ConvertFrom-Json).items | ForEach-Object { [string]$_.id })
}

function Get-LiveIds([string]$Url) {
  $f = [IO.Path]::GetTempFileName()
  try {
    $code = & $CurlExe -sSL --max-time 60 -o $f -w '%{http_code}' "$($Url.TrimEnd('/'))/data/news.js?nocache=$([guid]::NewGuid().ToString('N'))"
    if ($LASTEXITCODE -ne 0 -or $code -ne '200') { return @() }   # no news on the site yet
    return Get-NewsIds ([IO.File]::ReadAllText($f))
  } finally { Remove-Item $f -ErrorAction SilentlyContinue }
}

function Start-Workflow([string]$File, [string[]]$Fields = @()) {
  $args2 = @('workflow', 'run', $File, '--ref', 'main', '--repo', $env:GITHUB_REPOSITORY)
  foreach ($fld in $Fields) { $args2 += @('-f', $fld) }
  & gh @args2
  if ($LASTEXITCODE -ne 0) { throw "Could not start $File" }
}

if (-not $env:FINVIZ_API_TOKEN) { Write-Host 'FINVIZ_API_TOKEN is not set: nothing to watch.'; return }
if (-not $SiteUrl) { throw 'SITE_URL is not set' }
$clock = [Diagnostics.Stopwatch]::StartNew()
$lastDispatch = $null
$tmp = Join-Path ([IO.Path]::GetTempPath()) 'news-check.js'
while ($true) {
  $nowEt = Get-EasternNow
  if ($nowEt.DayOfWeek -in 'Saturday', 'Sunday') { Write-Host 'Weekend: not watching.'; break }
  if ($nowEt.TimeOfDay -ge $WindowEnd) { Write-Host 'News window is over for today.'; break }
  if ($nowEt.TimeOfDay -lt $WindowStart) {
    $sleep = [math]::Min(($WindowStart - $nowEt.TimeOfDay).TotalSeconds, $MaxMinutes * 60 - $clock.Elapsed.TotalSeconds)
    if ($sleep -le 0) { Write-Host 'Time limit reached before the window; starting a new watcher.'; Start-Workflow 'news.yml'; break }
    Write-Host ("{0:HH:mm} ET: waiting {1:n0} min for the news window." -f $nowEt, ($sleep / 60))
    Start-Sleep -Seconds ([int]$sleep)
    continue
  }

  Remove-Item $tmp -ErrorAction SilentlyContinue
  & "$PSScriptRoot/fetch-news.ps1" -OutFile $tmp
  if (Test-Path $tmp) {
    $fresh = Get-NewsIds ([IO.File]::ReadAllText($tmp))
    $live = Get-LiveIds $SiteUrl
    $new = @($fresh | Where-Object { $live -notcontains $_ })
    Write-Host ("{0:HH:mm} ET: {1} headlines, {2} not on the site" -f $nowEt, $fresh.Count, $new.Count)
    if ($new.Count -gt 0 -and ($null -eq $lastDispatch -or $clock.Elapsed - $lastDispatch -ge [TimeSpan]::FromMinutes($DispatchGapMinutes))) {
      Write-Host 'Starting "Refresh data and deploy" (news only).'
      Start-Workflow 'deploy.yml' @('news_only=true')
      $lastDispatch = $clock.Elapsed
    }
  }
  if ($clock.Elapsed.TotalMinutes -ge $MaxMinutes) { Write-Host 'Time limit reached; starting a new watcher.'; Start-Workflow 'news.yml'; break }
  Start-Sleep -Seconds ($PollMinutes * 60)
}
