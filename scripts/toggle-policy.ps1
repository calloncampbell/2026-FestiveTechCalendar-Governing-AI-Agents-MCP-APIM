<#
.SYNOPSIS
  Switch the per-beat APIM policy variants on stage. The invariant base (auth, routing, token metrics)
  lives in policy fragments and is included by every variant, so toggling never removes it.

.EXAMPLE
  ./scripts/toggle-policy.ps1 -Beat ratelimit
  ./scripts/toggle-policy.ps1 -ResourceGroup rg-santa-dev -ApimName apim-santa-xxxx -Beat baseline

  Beats: baseline | ratelimit (MCP APIs) | tokenlimit | contentsafety | semanticcache (model API)
  Switching a model beat replaces the previous model beat. 'baseline' resets BOTH MCP and model APIs.
  When -ResourceGroup or -ApimName are omitted, values are auto-detected from environment variables,
  `azd env get-values`, or the subscription's sole APIM instance.
#>
param(
    [string] $ResourceGroup,
    [string] $ApimName,
    [Parameter(Mandatory)] [ValidateSet('baseline', 'ratelimit', 'tokenlimit', 'contentsafety', 'semanticcache')] [string] $Beat
)
$ErrorActionPreference = 'Stop'
$policyDir = Join-Path $PSScriptRoot '..\infra\apim\policies'

$azdVals = @{}
if (-not ($ResourceGroup -and $ApimName -and $env:AZURE_SUBSCRIPTION_ID) -and (Get-Command azd -ErrorAction SilentlyContinue)) {
    $raw = azd env get-values 2>$null
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in $raw) {
            if ($line -match '^([A-Z0-9_]+)="?(.*?)"?$') { $azdVals[$Matches[1]] = $Matches[2] }
        }
    }
}

$sub = if ($env:AZURE_SUBSCRIPTION_ID) { $env:AZURE_SUBSCRIPTION_ID }
       elseif ($azdVals['AZURE_SUBSCRIPTION_ID']) { $azdVals['AZURE_SUBSCRIPTION_ID'] }
       else { az account show --query id -o tsv }
if (-not $sub) { throw 'Could not determine Azure subscription. Run `az login`.' }

if (-not $ResourceGroup) { $ResourceGroup = if ($env:AZURE_RESOURCE_GROUP) { $env:AZURE_RESOURCE_GROUP } else { $azdVals['AZURE_RESOURCE_GROUP'] } }
if (-not $ApimName)      { $ApimName      = if ($env:APIM_NAME)            { $env:APIM_NAME }            else { $azdVals['APIM_NAME'] } }

if (-not ($ResourceGroup -and $ApimName)) {
    $apims = az apim list --subscription $sub --query "[].{rg:resourceGroup,name:name}" -o json | ConvertFrom-Json
    if ($apims.Count -eq 1) {
        if (-not $ResourceGroup) { $ResourceGroup = $apims[0].rg }
        if (-not $ApimName)      { $ApimName      = $apims[0].name }
    }
}
if (-not ($ResourceGroup -and $ApimName)) {
    throw 'Pass -ResourceGroup and -ApimName (or run from an azd environment with AZURE_RESOURCE_GROUP and APIM_NAME).'
}

$base = "https://management.azure.com/subscriptions/$sub/resourceGroups/$ResourceGroup/providers/Microsoft.ApiManagement/service/$ApimName"

function Set-ApiPolicy([string] $apiId, [string] $file, [string] $keyNamedValue) {
    $xml = Get-Content (Join-Path $policyDir $file) -Raw
    if ($keyNamedValue) { $xml = $xml.Replace('__KEY_NV__', $keyNamedValue) }
    $body = @{ properties = @{ format = 'rawxml'; value = $xml } } | ConvertTo-Json -Depth 5 -Compress
    $tmp = New-TemporaryFile
    try {
        [IO.File]::WriteAllText($tmp.FullName, $body, [Text.UTF8Encoding]::new($false))
        az rest --method put --url "$base/apis/$apiId/policies/policy?api-version=2024-05-01" `
            --headers "Accept=application/json" "Content-Type=application/json" `
            --body "@$tmp" --output none
        if ($LASTEXITCODE -ne 0) { throw "Failed to update policy on '$apiId'." }
    } finally {
        Remove-Item $tmp -ErrorAction SilentlyContinue
    }
    Write-Host "  $apiId <- $file"
}

$mcpApis = @{ 'santa-naughty-nice-mcp' = 'functionKey'; 'santa-sleigh-mcp' = 'functionKey'; 'santa-existing-mcp' = 'mcpExtensionKey' }
$mcpFile = if ($Beat -eq 'ratelimit') { 'mcp-ratelimit.xml' } else { 'mcp-baseline.xml' }
$modelFile = switch ($Beat) {
    'tokenlimit'    { 'model-token-limit.xml' }
    'contentsafety' { 'model-content-safety.xml' }
    'semanticcache' { 'model-semantic-cache.xml' }
    'baseline'      { 'model-baseline.xml' }
    default         { $null }
}

Write-Host "Beat: $Beat ($ResourceGroup / $ApimName)"
if ($Beat -in 'baseline', 'ratelimit') {
    foreach ($api in $mcpApis.Keys) { Set-ApiPolicy $api $mcpFile $mcpApis[$api] }
}
if ($modelFile) { Set-ApiPolicy 'santa-model' $modelFile $null }
