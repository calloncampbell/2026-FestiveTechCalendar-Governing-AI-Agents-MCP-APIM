<#
.SYNOPSIS
  azd postdeploy: copy the Function App keys into APIM secret named values.
  Keys are read at deploy time and never written to the repo or azd env.
#>
$ErrorActionPreference = 'Continue'
$rg = $env:AZURE_RESOURCE_GROUP
$func = $env:FUNCTION_APP_NAME
$apim = $env:APIM_NAME
if (-not ($rg -and $func -and $apim)) { throw 'Run via azd (needs AZURE_RESOURCE_GROUP, FUNCTION_APP_NAME, APIM_NAME).' }

$sub = if ($env:AZURE_SUBSCRIPTION_ID) { $env:AZURE_SUBSCRIPTION_ID } else { az account show --query id -o tsv }

# Target the azd subscription explicitly: the az CLI default subscription can differ from azd's.
$siteUrl = "https://management.azure.com/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.Web/sites/$func"

# Best effort: the keys are optional, so this hook never fails azd. If a key is unavailable the
# APIM named value keeps its placeholder; rerun this script (azd hooks run postdeploy) or set it in the portal.
function Get-HostKeys {
    $json = az rest --method post --url "$siteUrl/host/default/listkeys?api-version=2022-03-01" 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Warning "Could not list Function host keys: $json"; return $null }
    return $json | ConvertFrom-Json
}

$keys = Get-HostKeys
$hostKey = $keys.functionKeys.default
$mcpKey = $keys.systemKeys.mcp_extension
if (-not $hostKey) { Write-Warning "Function host key 'default' not found; functionKey named value left unchanged." }
if (-not $mcpKey) { Write-Warning "mcp_extension system key not found (host may not have started); mcpExtensionKey named value left unchanged." }
$base = "https://management.azure.com/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.ApiManagement/service/$apim/namedValues"
function Set-NamedValue($name, $value) {
    $body = @{ properties = @{ displayName = $name; secret = $true; value = $value } } | ConvertTo-Json -Compress
    $tmp = New-TemporaryFile
    Set-Content -Path $tmp -Value $body -Encoding utf8
    az rest --method put --url "$base/$name`?api-version=2024-05-01" --body "@$tmp" --output none
    Remove-Item $tmp
    Write-Host "Updated APIM named value '$name'"
}
if ($hostKey) { Set-NamedValue 'functionKey' $hostKey }
if ($mcpKey) { Set-NamedValue 'mcpExtensionKey' $mcpKey }
exit 0
