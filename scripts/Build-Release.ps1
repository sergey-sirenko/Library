[CmdletBinding()]
param(
  [string]$Version = '',
  [string]$LazBuild = 'C:\Users\Sergey\AppData\Local\lazarus\lazbuild.exe',
  [string]$Compiler32 = "$PSScriptRoot\..\lib\toolchain32\app\bin\i386-win32\fpc.exe",
  [switch]$Native64,
  [switch]$AllowDirty
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression.FileSystem

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$typesFile = Join-Path $repoRoot 'src\uTypes.pas'
$typesText = Get-Content -LiteralPath $typesFile -Raw
$match = [regex]::Match($typesText, "APP_VERSION\s*=\s*'(?<version>\d+\.\d+\.\d+)'\s*;")
if (-not $match.Success) {
  throw 'Не удалось прочитать APP_VERSION из src\uTypes.pas.'
}

$appVersion = $match.Groups['version'].Value
if ([string]::IsNullOrWhiteSpace($Version)) {
  $Version = $appVersion
}
if ($Version -ne $appVersion) {
  throw "Запрошена версия $Version, но APP_VERSION равен $appVersion."
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') {
  throw "Некорректная версия: $Version."
}
if (-not (Test-Path -LiteralPath $LazBuild -PathType Leaf)) {
  throw "lazbuild не найден: $LazBuild"
}

if (-not $AllowDirty) {
  $status = & git -C $repoRoot status --porcelain
  if ($LASTEXITCODE -ne 0) {
    throw 'Не удалось проверить состояние Git.'
  }
  if ($status) {
    throw 'Рабочая копия содержит изменения. Зафиксируйте их перед выпуском релиза.'
  }
}

function Invoke-LazarusBuild([string]$ProjectFile) {
  & $LazBuild @buildOptions $ProjectFile
  if ($LASTEXITCODE -ne 0) {
    throw "Ошибка сборки проекта: $ProjectFile"
  }
}

function Test-UpdaterExecutable([string]$TargetBase = [System.IO.Path]::GetTempPath()) {
  $testName = "Library Updater Обновление-" + [guid]::NewGuid().ToString('N')
  $testRoot = [System.IO.Path]::GetFullPath((Join-Path ([System.IO.Path]::GetTempPath()) $testName))
  $targetRoot = [System.IO.Path]::GetFullPath((Join-Path $TargetBase ($testName + '-target')))
  New-Item -ItemType Directory -Path $testRoot | Out-Null
  New-Item -ItemType Directory -Path $targetRoot -Force | Out-Null
  try {
    $target = Join-Path $targetRoot 'Library.exe'
    $source = Join-Path $testRoot 'NewLibrary.exe'
    $log = Join-Path $testRoot 'updater.log'
    $marker = "$target.started"
    $helper = Join-Path $targetRoot 'LibraryUpdater.exe'
    [IO.File]::WriteAllText($helper, 'old-helper')
    [System.IO.File]::WriteAllText($target, 'old-version')
    Copy-Item -LiteralPath (Join-Path $buildRoot 'lib\tests\UpdaterProbe.exe') -Destination $source
    $arguments = "--wait-pid 0 --source `"$source`" --target `"$target`" " +
      "--restart `"$target`" --log `"$log`" --silent"
    $process = Start-Process -FilePath (Join-Path $buildRoot 'Prog\LibraryUpdater.exe') `
      -ArgumentList $arguments `
      -WindowStyle Hidden -Wait -PassThru
    if ($process.ExitCode -ne 0) {
      if (Test-Path -LiteralPath $log) {
        Get-Content -LiteralPath $log | Write-Host
      }
      throw "Updater завершился с кодом $($process.ExitCode) в успешном сценарии."
    }
    for ($i = 0; ($i -lt 50) -and (-not (Test-Path -LiteralPath $marker)); $i++) {
      Start-Sleep -Milliseconds 100
    }
    if (-not (Test-Path -LiteralPath $marker)) {
      throw 'Updater не запустил установленное приложение.'
    }
    if ((Get-Content -LiteralPath "$target.old" -Raw) -ne 'old-version') {
      throw 'Updater не сохранил предыдущую версию.'
    }
    if ((Get-FileHash -LiteralPath $target).Hash -ne
        (Get-FileHash -LiteralPath (Join-Path $buildRoot 'lib\tests\UpdaterProbe.exe')).Hash) {
      throw 'Установленный EXE отличается от подготовленного.'
    }

    if ((Get-FileHash $helper).Hash -ne (Get-FileHash "$buildRoot\Prog\LibraryUpdater.exe").Hash) {
      throw 'Установщик в папке приложения не обновлён.'
    }
    Remove-Item -LiteralPath $target,$marker,"$target.old" -Force
    [System.IO.File]::WriteAllText($target, 'rollback-version')
    if (Test-Path -LiteralPath $source) {
      Remove-Item -LiteralPath $source -Force
    }
    $process = Start-Process -FilePath (Join-Path $buildRoot 'Prog\LibraryUpdater.exe') `
      -ArgumentList $arguments `
      -WindowStyle Hidden -Wait -PassThru
    if ($process.ExitCode -ne 5) {
      throw 'Updater не сообщил об ошибке отсутствующего нового EXE.'
    }
    if ((Get-Content -LiteralPath $log -Raw -Encoding UTF8) -notmatch 'новый Library\.exe, код 2\.') {
      throw 'Updater не сохранил системный код ошибки отсутствующего файла.'
    }
    if ((Get-Content -LiteralPath $target -Raw) -ne 'rollback-version') {
      throw 'Updater не восстановил предыдущую версию после ошибки.'
    }

    Copy-Item -LiteralPath (Join-Path $buildRoot 'lib\tests\UpdaterProbe.exe') -Destination $source
    $missingRestart = Join-Path $targetRoot 'Missing.exe'
    $restartArguments = $arguments.Replace("--restart `"$target`"", "--restart `"$missingRestart`"")
    $process = Start-Process -FilePath (Join-Path $buildRoot 'Prog\LibraryUpdater.exe') `
      -ArgumentList $restartArguments `
      -WindowStyle Hidden -Wait -PassThru
    if (($process.ExitCode -ne 6) -or
        ((Get-Content -LiteralPath $target -Raw) -ne 'rollback-version')) {
      throw 'Updater не восстановил предыдущую версию после ошибки перезапуска.'
    }
    Write-Host "Установка, код ошибки и оба сценария отката проверены: $TargetBase"
  }
  finally {
    foreach ($cleanup in @(
      @{ Path = $testRoot; Base = [System.IO.Path]::GetTempPath(); Name = $testName },
      @{ Path = $targetRoot; Base = $TargetBase; Name = ($testName + '-target') }
    )) {
      $expectedPath = [System.IO.Path]::GetFullPath((Join-Path $cleanup.Base $cleanup.Name))
      if (($cleanup.Path -ne $expectedPath) -or
          ([System.IO.Path]::GetFileName($cleanup.Path) -ne $cleanup.Name)) {
        throw "Недопустимый путь удаления тестовых файлов: $($cleanup.Path)"
      }
      if (Test-Path -LiteralPath $cleanup.Path) {
        Remove-Item -LiteralPath $cleanup.Path -Recurse -Force
      }
    }
  }
}

function Assert-Machine([string]$FileName, [int]$Machine) {
  $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($FileName))
  try {
    $reader.BaseStream.Position = 60
    $reader.BaseStream.Position = $reader.ReadInt32()
    if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne $Machine) {
      throw "Неверная архитектура файла $FileName"
    }
  }
  finally {
    $reader.Dispose()
  }
}

$distDir = Join-Path $repoRoot 'dist'
if ($AllowDirty) {
  $distDir = Join-Path $distDir ('local-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
}
if ($Native64) {
  $distDir = Join-Path $distDir 'native-x64'
}
else {
  $Compiler32 = (Resolve-Path -LiteralPath $Compiler32).Path
}
$work = Join-Path $repoRoot ('lib\build-' + [guid]::NewGuid().ToString('N'))
$platform = if ($Native64) { 'win64' } else { 'win32' }
function New-LibraryPackage {
  $buildRoot = Join-Path $work $platform
  if ($platform -eq 'win32') {
    $buildOptions = @('--cpu=i386','--os=win32',"--compiler=$Compiler32")
    $machine = 0x014c
  }
  else {
    $buildOptions = @('--cpu=x86_64','--os=win64')
    $machine = 0x8664
  }
  # Изолируем выходные каталоги Lazarus и не заменяем рабочие EXE.
  New-Item -ItemType Directory -Path "$buildRoot\Prog","$buildRoot\tests" -Force | Out-Null
  foreach ($item in @('src','resources','Library.ico','Library.rc','Library.lpi','LibraApp.lpr','LibraryUpdater.lpi','LibraryUpdater.lpr')) {
    Copy-Item -LiteralPath (Join-Path $repoRoot $item) -Destination $buildRoot -Recurse
  }
  Copy-Item -Path "$repoRoot\tests\Updater*.lp?" -Destination "$buildRoot\tests"
  New-Item -ItemType Directory -Path $distDir -Force | Out-Null
  Invoke-LazarusBuild (Join-Path $buildRoot 'Library.lpi')
  Invoke-LazarusBuild (Join-Path $buildRoot 'LibraryUpdater.lpi')
  Invoke-LazarusBuild (Join-Path $buildRoot 'tests\UpdaterTests.lpi')
  Invoke-LazarusBuild (Join-Path $buildRoot 'tests\UpdaterProbe.lpi')

  $testExe = Join-Path $buildRoot 'lib\tests\UpdaterTests.exe'
  foreach ($exe in @('Prog\Library.exe','Prog\LibraryUpdater.exe','lib\tests\UpdaterProbe.exe','lib\tests\UpdaterTests.exe')) {
    Assert-Machine (Join-Path $buildRoot $exe) $machine
  }
  & $testExe
  if ($LASTEXITCODE -ne 0) {
    throw 'Тесты обновления завершились с ошибкой.'
  }


  Test-UpdaterExecutable
  $tempVolume = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetTempPath())
  $repoVolume = [System.IO.Path]::GetPathRoot($buildRoot)
  if ($tempVolume -ne $repoVolume) {
    Test-UpdaterExecutable (Join-Path $buildRoot 'lib\tests')
  }
  else {
    Write-Warning 'Проверка переноса между дисками пропущена: TEMP и репозиторий на одном диске.'
  }

  $appExe = Join-Path $buildRoot 'Prog\Library.exe'
  $updaterExe = Join-Path $buildRoot 'Prog\LibraryUpdater.exe'
  $instruction = Join-Path $repoRoot 'docs\Инструкция_установки_новой_версии.md'
  foreach ($requiredFile in @($appExe, $updaterExe, $instruction)) {
    if (-not (Test-Path -LiteralPath $requiredFile -PathType Leaf)) {
      throw "Не найден файл релиза: $requiredFile"
    }
  }

  $stageDir = Join-Path $buildRoot 'Prog'
  Copy-Item -LiteralPath $instruction -Destination (Join-Path $stageDir 'INSTALL.md')

  $assetName = "Library-v$Version-$platform.zip"
  $archiveFile = Join-Path $distDir $assetName
  Push-Location $stageDir
  try {
    Compress-Archive -LiteralPath @(
      'Library.exe',
      'LibraryUpdater.exe',
      'INSTALL.md'
    ) -DestinationPath $archiveFile -CompressionLevel Optimal
  }
  finally {
    Pop-Location
  }

  $entries = [System.IO.Compression.ZipFile]::OpenRead($archiveFile)
  try {
    $entryNames = @($entries.Entries | ForEach-Object FullName | Sort-Object)
    $expectedNames = @(
      'Library.exe',
      'LibraryUpdater.exe',
      'INSTALL.md'
    ) | Sort-Object
    if (($entryNames.Count -ne 3) -or
        (Compare-Object -ReferenceObject $expectedNames -DifferenceObject $entryNames)) {
      throw 'Созданный ZIP содержит неожиданный набор файлов.'
    }
  }
  finally {
    $entries.Dispose()
  }

  $hash = (Get-FileHash -LiteralPath $archiveFile -Algorithm SHA256).Hash.ToLowerInvariant()
  $hashFile = "$archiveFile.sha256"
  Set-Content -LiteralPath $hashFile -Value "$hash  $assetName" -Encoding ascii

  & $testExe $archiveFile
  if ($LASTEXITCODE -ne 0) {
    throw 'Проверка содержимого release-архива завершилась с ошибкой.'
  }

  if (-not $Native64) {
    # Клиенты до 1.11.0 ищут только это имя. Оба ZIP содержат один и тот же Win32.
    $legacyName = "Library-v$Version-win64.zip"
    $legacyFile = Join-Path $distDir $legacyName
    [IO.File]::Copy($archiveFile, $legacyFile, $false)
    if ((Get-FileHash $legacyFile).Hash -ne $hash) { throw 'Ошибка копирования ZIP.' }
    Set-Content -LiteralPath "$legacyFile.sha256" -Value "$hash  $legacyName" -Encoding ascii
  }
  Write-Host "Готов архив: $archiveFile"
  Write-Host "SHA-256: $hash"
  Write-Host "Файл суммы: $hashFile"
}

New-LibraryPackage
