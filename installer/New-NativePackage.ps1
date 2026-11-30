# Build the one offline deployment package from the already tested publish tree.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$PublishDirectory,
      [Parameter(Mandatory)][string]$Output,
      [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string]$Commit,
      [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string]$SourceTree)
$ErrorActionPreference='Stop';Set-StrictMode -Version Latest
& (Join-Path $PSScriptRoot 'Sync-VendorLock.ps1')|Out-Null
. (Join-Path $PSScriptRoot 'VendorLock.Generated.ps1')
$Output=[IO.Path]::GetFullPath($Output)
if(Test-Path -LiteralPath $Output){throw 'PACKAGE_ALREADY_EXISTS'}
$parent=Split-Path -Parent $Output
[void][IO.Directory]::CreateDirectory($parent)
$stage=Join-Path $parent ('build-'+[guid]::NewGuid().ToString('N'))
$zip=$stage+'.vendor.zip'
try{
    [void][IO.Directory]::CreateDirectory($stage)
    $native=Join-Path $stage 'native';$client=Join-Path $stage 'client'
    [void][IO.Directory]::CreateDirectory($native);[void][IO.Directory]::CreateDirectory($client)
    Copy-Item -Path (Join-Path $PublishDirectory '*') -Destination $native -Recurse
    if(-not(Test-Path -LiteralPath (Join-Path $native 'WindowsAdminMCP.exe') -PathType Leaf)){throw 'PUBLISH_EXE_MISSING'}
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'NativeStartup.ps1') -Destination $native
    Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'WindowsAdminMCP.ps1') -Destination $native
    # The canonical operator must be self-contained after installation.
    # Hash these scripts in manifest.json like all other deployed files.
    $helpers=Join-Path $native 'installer'
    [void][IO.Directory]::CreateDirectory($helpers)
    foreach($name in @('Install-Native.ps1','Update-Native.ps1','Update-OperatorTask.ps1','NativeFileSwap.ps1','BackupRetention.ps1','VendorLock.Generated.ps1','Check-LocalClient.ps1')){
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $helpers
    }
    Invoke-WebRequest -Uri $VendorLockZipSource -OutFile $zip
    if((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -cne $VendorLockZipSha256){throw 'VENDOR_ZIP_HASH_INVALID'}
    $archive=[IO.Compression.ZipFile]::OpenRead($zip)
    try{
        $entries=@($archive.Entries|Where-Object Name -ceq 'tunnel-client-runtime.exe')
        if($entries.Count -ne 1){throw 'VENDOR_EXE_MISSING'}
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0],(Join-Path $client 'tunnel-client-runtime.exe'))
    }finally{$archive.Dispose()}
    if((Get-FileHash -LiteralPath (Join-Path $client 'tunnel-client-runtime.exe')).Hash -cne $VendorLockExeSha256){throw 'VENDOR_EXE_HASH_INVALID'}
    $files=[ordered]@{}
    foreach($file in (Get-ChildItem -LiteralPath $stage -File -Recurse|Sort-Object FullName)){
        $relative=[IO.Path]::GetRelativePath($stage,$file.FullName).Replace('\','/')
        $files[$relative]=(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    $product=[Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $native 'WindowsAdminMCP.exe')).ProductVersion
    $mcpVersion=($product -split '\+')[0]
    if($mcpVersion -notmatch '^\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?$'){throw 'MCP_VERSION_METADATA_INVALID'}
    if($product -cne ($mcpVersion+'+'+$SourceTree)){throw 'PACKAGE_BUILD_TREE_IDENTITY_MISMATCH'}
    $metadata=[ordered]@{schema=1;commit=$Commit;source_tree=$SourceTree;mcp_version=$mcpVersion;vendor_version=$VendorLockVersion;vendor_zip_sha256=$VendorLockZipSha256;store_schema=5;files=$files}
    [IO.File]::WriteAllText((Join-Path $stage 'manifest.json'),($metadata|ConvertTo-Json -Depth 4),[Text.UTF8Encoding]::new($false))
    [IO.Compression.ZipFile]::CreateFromDirectory($stage,$Output,[IO.Compression.CompressionLevel]::Optimal,$false)
    [pscustomobject]@{package=$Output;sha256=(Get-FileHash -LiteralPath $Output).Hash;files=$files.Count;commit=$Commit}|ConvertTo-Json -Compress
}finally{
    if(Test-Path -LiteralPath $zip){Remove-Item -LiteralPath $zip -Force}
    if(Test-Path -LiteralPath $stage){Remove-Item -LiteralPath $stage -Recurse -Force}
}
