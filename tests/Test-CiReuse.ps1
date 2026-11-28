# Pure provenance tests: no GitHub token, network access, download, or native install.
$ErrorActionPreference='Stop';Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../installer/Reuse-PrBuild.ps1') -MainCommit ('a'*40) -PrHead ('b'*40) -PrNumber 12 -RunId 123 -Destination 'unused'
function Check($passed,[string]$name){if(-not $passed){throw "FAIL $name"};Write-Host "PASS $name"}
function Reject([scriptblock]$body,[string]$reason){
    try{& $body;return $false}catch{return $_.Exception.Message -ceq $reason}
}
$main='a'*40;$head='b'*40;$tree='c'*40;$mergeSha='d'*40
$pr=[pscustomobject]@{number=12;merged_at='2026-11-28';merge_commit_sha=$main;
    base=[pscustomobject]@{ref='main'};head=[pscustomobject]@{sha=$head;ref='ci-fix';repo=[pscustomobject]@{full_name='owner/repo'}}}
$run=[pscustomobject]@{id=123;event='pull_request';head_sha=$head;head_branch='ci-fix';
    head_repository=[pscustomobject]@{full_name='owner/repo'};status='completed';conclusion='success';
    pull_requests=@([pscustomobject]@{number=12})}
$merge=[pscustomobject]@{tree=[pscustomobject]@{sha=$tree};parents=@(
    [pscustomobject]@{sha='e'*40},[pscustomobject]@{sha=$head})}
$headGit=[pscustomobject]@{sha=$head;tree=[pscustomobject]@{sha=$tree}}
Assert-PrHeadTree $headGit $head $tree
Check (Reject {Assert-PrHeadTree $headGit $head ('f'*40)} 'REUSE_PR_HEAD_TREE_MISMATCH') 'reuse.head_tree_is_independent_anchor'
Assert-PrBuildIdentity $pr $run $merge $main $head $tree 12 123
Check $true 'reuse.proven_same_tree_and_successful_pr'
Assert-PrBuildIdentity $pr $run $null $main $head $tree 12 123
Check $true 'reuse.deleted_merge_ref_safe_only_with_head_tree_anchor'
Check (Reject {Assert-PrBuildIdentity $pr $run $merge $main $head ('f'*40) 12 123} 'REUSE_SOURCE_TREE_MISMATCH') 'reuse.changed_main_tree_denied'
$merge.parents[1].sha='f'*40
Check (Reject {Assert-PrBuildIdentity $pr $run $merge $main $head $tree 12 123} 'REUSE_SOURCE_TREE_MISMATCH') 'reuse.tested_merge_must_contain_pr_head'
$merge.parents[1].sha=$head
$run.conclusion='failure'
Check (Reject {Assert-PrBuildIdentity $pr $run $merge $main $head $tree 12 123} 'REUSE_PR_PROVENANCE_INVALID') 'reuse.failed_pr_ci_denied'
$run.conclusion='success';$pr.merge_commit_sha='f'*40
Check (Reject {Assert-PrBuildIdentity $pr $run $merge $main $head $tree 12 123} 'REUSE_PR_PROVENANCE_INVALID') 'reuse.foreign_main_merge_denied'
$pr.merge_commit_sha=$main
$art=[pscustomobject]@{id=8;name='WindowsAdminMCP-offline-package';expired=$false;
    size_in_bytes=50000000;digest=('sha256:'+('a'*64));workflow_run=[pscustomobject]@{id=123;head_sha=$head}}
Check ((Assert-PrArtifact @($art) 123 $head).id -eq 8) 'reuse.exact_run_and_artifact_digest'
Check (Reject {Assert-PrArtifact @($art,$art) 123 $head} 'REUSE_ARTIFACT_IDENTITY_INVALID') 'reuse.duplicate_artifact_denied'
$art.digest='sha256:' + ('g'*64)
Check (Reject {Assert-PrArtifact @($art) 123 $head} 'REUSE_ARTIFACT_IDENTITY_INVALID') 'reuse.invalid_outer_digest_denied'
$receipt=[pscustomobject]@{schema=1;commit=$mergeSha;run_id=123;sha256=('A'*64)}
Assert-PrReceipt $receipt $mergeSha 123
Check $true 'reuse.receipt_bound_to_tested_merge_and_run'
Check (Reject {Assert-PrReceipt $receipt $main 123} 'REUSE_RECEIPT_INVALID') 'reuse.mismatched_receipt_commit_denied'
Check (Reject {Assert-PrReceipt $receipt $mergeSha 124} 'REUSE_RECEIPT_INVALID') 'reuse.mismatched_receipt_run_denied'
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('reuse-fixture-'+[guid]::NewGuid().ToString('N'))
try{
    $src=Join-Path $fixture 'src';$out=Join-Path $fixture 'out'
    $zip=Join-Path $fixture 'pr-package.zip'
    [void][IO.Directory]::CreateDirectory((Join-Path $src 'native/installer'))
    [IO.File]::WriteAllText((Join-Path $src 'native/WindowsAdminMCP.exe'),'fake candidate')
    [IO.File]::WriteAllText((Join-Path $src 'native/installer/Update-Native.ps1'),'do not reuse scripts')
    $hashes=@{}
    foreach($file in (Get-ChildItem -LiteralPath (Join-Path $src 'native') -Recurse -File)){
        $key=[IO.Path]::GetRelativePath($src,$file.FullName).Replace('\','/')
        $hashes[$key]=(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    [IO.File]::WriteAllText((Join-Path $src 'manifest.json'),(@{source_tree=$tree;files=$hashes}|ConvertTo-Json))
    [IO.Compression.ZipFile]::CreateFromDirectory($src,$zip)
    Expand-VerifiedPrNative $zip $out $tree
    Check ((Get-Content -LiteralPath (Join-Path $out 'WindowsAdminMCP.exe') -Raw) -ceq 'fake candidate' -and
        -not(Test-Path -LiteralPath (Join-Path $out 'installer/Update-Native.ps1'))) 'reuse.only_verified_publish_bytes_extracted'
    Check (Reject {Expand-VerifiedPrNative $zip (Join-Path $fixture 'wrong') ('e'*40)} 'REUSE_PACKAGE_TREE_NOT_BOUND') 'reuse.refuses_wrong_manifest_tree'
}finally{if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}}
$artifactFixture=Join-Path ([IO.Path]::GetTempPath()) ('reuse-wrapper-'+[guid]::NewGuid().ToString('N'))
try{
    $source=Join-Path $artifactFixture 'files'
    [void][IO.Directory]::CreateDirectory((Join-Path $source 'runner-temp'))
    [void][IO.Directory]::CreateDirectory((Join-Path $source 'checkout/installer'))
    [IO.File]::WriteAllText((Join-Path $source 'runner-temp/WindowsAdminMCP-update.json'),'verified-receipt')
    [IO.File]::WriteAllText((Join-Path $source 'checkout/installer/WindowsAdminMCP-win-x64.zip'),'fixture-package')
    $wrapper=Join-Path $artifactFixture 'outer.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($source,$wrapper)
    $zip=[IO.Compression.ZipFile]::OpenRead($wrapper)
    try{
        $output=Join-Path $artifactFixture 'receipt.json'
        Extract-Entry $zip 'WindowsAdminMCP-update.json' $output
        Check ((Get-Content -LiteralPath $output -Raw) -ceq 'verified-receipt') 'reuse.wrapper_accepts_unique_nested_receipt'
        Extract-Entry $zip 'WindowsAdminMCP-win-x64.zip' (Join-Path $artifactFixture 'inner.zip')
        Check $true 'reuse.wrapper_accepts_unique_nested_package'
        [IO.File]::WriteAllText((Join-Path $source 'checkout/installer/WindowsAdminMCP-update.json'),'duplicate')
    }finally{$zip.Dispose()}
    $duplicate=Join-Path $artifactFixture 'duplicate.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($source,$duplicate)
    $zip=[IO.Compression.ZipFile]::OpenRead($duplicate)
    try{
        Check (Reject {Extract-Entry $zip 'WindowsAdminMCP-update.json' (Join-Path $artifactFixture 'ambiguous.json')} 'REUSE_ZIP_ENTRY_MISSING_OR_DUPLICATE') 'reuse.wrapper_denies_ambiguous_leaf'
    }finally{$zip.Dispose()}
}finally{if(Test-Path -LiteralPath $artifactFixture){Remove-Item -LiteralPath $artifactFixture -Recurse -Force}}
