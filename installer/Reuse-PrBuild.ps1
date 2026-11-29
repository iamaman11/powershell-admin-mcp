# Reuse a successful PR's compiled application when its exact tested source
# tree is the tree now on main. The deployable package is rebuilt and tested
# against the new main commit; neither a PR manifest nor a PR receipt is shipped.
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string]$MainCommit,
      [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string]$PrHead,
      [Parameter(Mandatory)][ValidateRange(1,2147483647)][int]$PrNumber,
      [Parameter(Mandatory)][ValidateRange(1,9223372036854775807)][long]$RunId,
      [Parameter(Mandatory)][string]$Destination)
$ErrorActionPreference='Stop';Set-StrictMode -Version Latest

function Assert-PrBuildIdentity($pr,$run,$merge,[string]$main,[string]$head,[string]$tree,[int]$number,[long]$id){
    if($pr.number -ne $number -or -not $pr.merged_at -or $pr.merge_commit_sha -cne $main -or
       $pr.base.ref -cne 'main' -or $pr.head.sha -cne $head -or
       $run.id -ne $id -or $run.event -cne 'pull_request' -or
       $run.head_sha -cne $head -or $run.head_branch -cne $pr.head.ref -or
       $run.head_repository.full_name -cne $pr.head.repo.full_name -or
       $run.status -cne 'completed' -or $run.conclusion -cne 'success' -or
       (@($run.pull_requests).Count -gt 0 -and
        @($run.pull_requests|Where-Object number -eq $number).Count -eq 0)){
        throw 'REUSE_PR_PROVENANCE_INVALID'
    }
    # refs/pull/N/merge disappears after merging. If GitHub still retains
    # that synthetic commit, prove the second parent and exact tested tree.
    # Otherwise the caller must prove that PR HEAD's own tree equals main's
    # tree AND that this same tree is embedded in the verified PR executable.
    if($null -ne $merge -and ($merge.tree.sha -cne $tree -or
        @($merge.parents).Count -ne 2 -or $merge.parents[1].sha -cne $head)){
        throw 'REUSE_SOURCE_TREE_MISMATCH'
    }
}
function Assert-PrHeadTree($commit,[string]$head,[string]$tree){
    if($commit.sha -cne $head -or $commit.tree.sha -cne $tree){
        throw 'REUSE_PR_HEAD_TREE_MISMATCH'
    }
}
function Assert-PrArtifact($artifacts,[long]$id,[string]$head){
    $matching=@($artifacts|Where-Object {$_ -and $_.name -ceq 'WindowsAdminMCP-offline-package' -and
        $_.expired -eq $false -and $_.workflow_run.id -eq $id -and $_.workflow_run.head_sha -ceq $head})
    if($matching.Count -ne 1 -or [long]$matching[0].id -le 0 -or
       [long]$matching[0].size_in_bytes -le 0 -or [long]$matching[0].size_in_bytes -gt 268435456 -or
       [string]$matching[0].digest -cnotmatch '^sha256:[a-f0-9]{64}$'){
        throw 'REUSE_ARTIFACT_IDENTITY_INVALID'
    }
    return $matching[0]
}
function Assert-PrReceipt($receipt,[string]$mergeSha,[long]$id){
    if($receipt.schema -ne 1 -or $receipt.commit -cne $mergeSha -or
       $mergeSha -cnotmatch '^[a-f0-9]{40}$' -or
       [string]$receipt.run_id -cne [string]$id -or
       [string]$receipt.sha256 -cnotmatch '^[A-Fa-f0-9]{64}$'){
        throw 'REUSE_RECEIPT_INVALID'
    }
}
function Get-GithubJson([string]$path){
    $result=& gh api $path
    if($LASTEXITCODE -ne 0){throw 'REUSE_GITHUB_API_FAILED'}
    return ($result|ConvertFrom-Json -Depth 50)
}
function Save-GithubArtifact([long]$artifactId,[string]$path,[long]$bytes,[string]$digest){
    # Never send the GH token to the redirected artifact storage host.
    $first=[Net.Http.HttpClientHandler]::new();$first.AllowAutoRedirect=$false
    $client=[Net.Http.HttpClient]::new($first)
    try{
        $req=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,
            "https://api.github.com/repos/$env:GITHUB_REPOSITORY/actions/artifacts/$artifactId/zip")
        $req.Headers.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$env:GH_TOKEN)
        $req.Headers.UserAgent.ParseAdd('WindowsAdminMCP-CI')
        try{
            $response=$client.SendAsync($req).GetAwaiter().GetResult()
            try{
                if([int]$response.StatusCode -notin @(302,303) -or
                   $null -eq $response.Headers.Location -or
                   $response.Headers.Location.Scheme -cne 'https'){
                    throw 'REUSE_ARTIFACT_REDIRECT_INVALID'
                }
                $uri=$response.Headers.Location
            }finally{$response.Dispose()}
        }finally{$req.Dispose()}
    }finally{$client.Dispose();$first.Dispose()}
    $handler=[Net.Http.HttpClientHandler]::new();$handler.AllowAutoRedirect=$false
    $download=[Net.Http.HttpClient]::new($handler)
    try{
        $response=$download.GetAsync($uri,[Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        try{
            if([int]$response.StatusCode -ne 200 -or
               ($response.Content.Headers.ContentLength -and $response.Content.Headers.ContentLength -ne $bytes)){
                throw 'REUSE_ARTIFACT_DOWNLOAD_INVALID'
            }
            $source=$response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $dest=[IO.File]::Open($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
            try{
                $buffer=[byte[]]::new(65536);[long]$total=0
                while(($read=$source.Read($buffer,0,$buffer.Length)) -gt 0){
                    $total+=$read
                    if($total -gt 268435456 -or $total -gt $bytes){throw 'REUSE_ARTIFACT_SIZE_LIMIT'}
                    $dest.Write($buffer,0,$read)
                }
                if($total -ne $bytes){throw 'REUSE_ARTIFACT_LENGTH_MISMATCH'}
            }finally{$dest.Dispose();$source.Dispose()}
        }finally{$response.Dispose()}
    }finally{$download.Dispose();$handler.Dispose()}
    if((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $digest.Substring(7)){
        throw 'REUSE_ARTIFACT_SHA256_MISMATCH'
    }
}
function Extract-Entry($archive,[string]$name,[string]$path){
    # upload-artifact preserves relative directory prefixes for mixed
    # runner.temp and checkout inputs. Select by the *unique* leaf name,
    # and extract only to our own explicit private destination path.
    $entries=@($archive.Entries|Where-Object Name -CEQ $name)
    if($entries.Count -ne 1){throw 'REUSE_ZIP_ENTRY_MISSING_OR_DUPLICATE'}
    [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0],$path)
}
function Expand-VerifiedPrNative([string]$package,[string]$destination,[string]$tree){
    $zip=[IO.Compression.ZipFile]::OpenRead($package)
    try{
        if($zip.Entries.Count -gt 2200){throw 'REUSE_PACKAGE_ENTRY_LIMIT'}
        $manifestEntries=@($zip.Entries|Where-Object FullName -CEQ 'manifest.json')
        if($manifestEntries.Count -ne 1){throw 'REUSE_MANIFEST_MISSING'}
        $reader=[IO.StreamReader]::new($manifestEntries[0].Open())
        try{$manifest=$reader.ReadToEnd()|ConvertFrom-Json -AsHashtable}finally{$reader.Dispose()}
        if($manifest.source_tree -cne $tree){throw 'REUSE_PACKAGE_TREE_NOT_BOUND'}
        $expected=$manifest.files
        $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        [long]$total=0
        [void][IO.Directory]::CreateDirectory($destination)
        foreach($entry in $zip.Entries){
            $name=$entry.FullName.Replace('\','/')
            if($name -ceq 'manifest.json'){continue}
            if($name -cnotmatch '^(native|client)/[A-Za-z0-9_./+-]+$' -or
               $name.Split('/') -contains '..' -or $name.Split('/') -contains '.' -or
               $name.Contains('//') -or -not $seen.Add($name) -or
               -not $expected.Contains($name)) {throw 'REUSE_PACKAGE_PATH_INVALID'}
            $total+=$entry.Length
            if($total -gt 536870912){throw 'REUSE_PACKAGE_SIZE_LIMIT'}
            if($name -notmatch '^native/' -or $name -match '\.ps1$'){continue}
            $relative=$name.Substring(7)
            $target=Join-Path $destination ($relative.Replace('/',[IO.Path]::DirectorySeparatorChar))
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $target))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,$target)
            if((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -cne $expected[$name]){
                throw 'REUSE_PUBLISH_FILE_HASH_MISMATCH'
            }
        }
        if(-not(Test-Path -LiteralPath (Join-Path $destination 'WindowsAdminMCP.exe') -PathType Leaf)){
            throw 'REUSE_PUBLISH_EXE_MISSING'
        }
    }finally{$zip.Dispose()}
}
# Importing functions in unit tests must not contact GitHub or touch the CI runner.
if($MyInvocation.InvocationName -eq '.'){return}
if($env:GITHUB_ACTIONS -cne 'true' -or $env:GITHUB_EVENT_NAME -cne 'push' -or
   $env:GITHUB_REF -cne 'refs/heads/main' -or $env:GITHUB_SHA -cne $MainCommit -or
   $env:GITHUB_REPOSITORY -cne 'iamaman11/powershell-admin-mcp' -or -not $env:GH_TOKEN){
    throw 'REUSE_MAIN_CI_CONTEXT_REQUIRED'
}
if(Test-Path -LiteralPath $Destination){throw 'REUSE_DESTINATION_EXISTS'}
$tree=(& git rev-parse 'HEAD^{tree}').Trim()
if($LASTEXITCODE -ne 0 -or $tree -cnotmatch '^[a-f0-9]{40}$'){throw 'REUSE_SOURCE_TREE_UNAVAILABLE'}
$pr=Get-GithubJson "repos/$env:GITHUB_REPOSITORY/pulls/$PrNumber"
$run=Get-GithubJson "repos/$env:GITHUB_REPOSITORY/actions/runs/$RunId"
# Read the SHA in the PR's own receipt before fetching the synthetic commit.
$artifacts=(Get-GithubJson "repos/$env:GITHUB_REPOSITORY/actions/runs/$RunId/artifacts?per_page=100").artifacts
$artifact=Assert-PrArtifact $artifacts $RunId $PrHead
$scratch=Join-Path $env:RUNNER_TEMP ('wmcp-pr-reuse-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($scratch)
try{
    $outer=Join-Path $scratch 'artifact.zip'
    Save-GithubArtifact $artifact.id $outer $artifact.size_in_bytes $artifact.digest
    $wrapper=[IO.Compression.ZipFile]::OpenRead($outer)
    try{
        if($wrapper.Entries.Count -gt 32 -or @($wrapper.Entries|Where-Object {$_ -and
            ($_.FullName.Contains('..') -or $_.FullName.StartsWith('/'))}).Count){throw 'REUSE_WRAPPER_INVALID'}
        $receiptPath=Join-Path $scratch 'receipt.json';$package=Join-Path $scratch 'package.zip'
        Extract-Entry $wrapper 'WindowsAdminMCP-update.json' $receiptPath
        Extract-Entry $wrapper 'WindowsAdminMCP-win-x64.zip' $package
    }finally{$wrapper.Dispose()}
    if((Get-Item -LiteralPath $receiptPath).Length -gt 4096){throw 'REUSE_RECEIPT_TOO_LARGE'}
    $receipt=Get-Content -LiteralPath $receiptPath -Raw|ConvertFrom-Json
    Assert-PrReceipt $receipt $receipt.commit $RunId
    $headGit=Get-GithubJson "repos/$env:GITHUB_REPOSITORY/git/commits/$PrHead"
    Assert-PrHeadTree $headGit $PrHead $tree
    $merge=$null
    try{$merge=Get-GithubJson "repos/$env:GITHUB_REPOSITORY/git/commits/$($receipt.commit)"}
    catch{Write-Host 'REUSE_SYNTHETIC_MERGE_NOT_RETAINED; verified PR HEAD tree required instead'}
    Assert-PrBuildIdentity $pr $run $merge $MainCommit $PrHead $tree $PrNumber $RunId
    if((Get-FileHash -LiteralPath $package -Algorithm SHA256).Hash -cne $receipt.sha256){throw 'REUSE_PACKAGE_SHA256_MISMATCH'}
    $validated=& (Join-Path $PSScriptRoot 'Install-Native.ps1') -Action Verify -PackagePath $package -ExpectedSha256 $receipt.sha256 -ExpectedCommit $receipt.commit|ConvertFrom-Json
    if($validated.status -cne 'VERIFIED' -or $validated.commit -cne $receipt.commit){throw 'REUSE_PACKAGE_NOT_VERIFIED'}
    Expand-VerifiedPrNative $package $Destination $tree
    Write-Host "REUSED_PR_BINARY_TREE=$tree PR=$PrNumber RUN=$RunId"
}finally{
    if(Test-Path -LiteralPath $scratch){Remove-Item -LiteralPath $scratch -Recurse -Force}
}
