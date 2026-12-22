<#
.SYNOPSIS
Кладёт сборку в ветку этого репозитория: копирует файлы, строит manifest.json и делает локальный коммит.

.DESCRIPTION
Ничего не отправляет: после проверки выполните git push сами.
Из каталога .vrpg источника берутся только cover.png и changelog.md.

.EXAMPLE
.\publish.ps1 -Source D:\packs\void-vrpg -Build void-vrpg
#>
[CmdletBinding()]
param(
    # Каталог с файлами клиента (mods, config, launch.json и т. д.)
    [Parameter(Mandatory)] [string] $Source,
    # Короткое имя сборки, как в панели
    [Parameter(Mandatory)] [ValidatePattern('^[a-z0-9][a-z0-9-]{1,40}$')] [string] $Build,
    # Ветка сборки (поле «ref» в панели); по умолчанию совпадает с именем сборки
    [string] $Branch,
    # Каталоги, где у игрока удаляются лишние файлы
    [string[]] $Managed = @('mods'),
    # Путь к vrpg.exe из репозитория лаунчера
    [string] $Vrpg = (Join-Path $PSScriptRoot '..\VOID VRPG Launcher\target\release\vrpg.exe')
)

$ErrorActionPreference = 'Stop'
if (-not $Branch) { $Branch = $Build }
if ($Branch -eq 'main') { throw 'Ветка main не может быть сборкой: в ней лежит сам скрипт.' }
if (-not (Test-Path -LiteralPath $Source -PathType Container)) { throw "Нет каталога $Source" }
if (-not (Test-Path -LiteralPath $Vrpg -PathType Leaf)) { throw "Нет $Vrpg. Соберите: cargo build --release -p vrpg-cli" }
$Source = (Resolve-Path -LiteralPath $Source).Path.TrimEnd('\')
$Vrpg = (Resolve-Path -LiteralPath $Vrpg).Path

# git пишет служебные сообщения в stderr, поэтому успех проверяется по коду выхода
function Invoke-Git {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & git -c core.autocrlf=false -c core.safecrlf=false -c core.quotepath=false @args }
    finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' '): код $LASTEXITCODE" }
}

function Test-GitRef([string] $Name) {
    & git -C $PSScriptRoot show-ref --verify --quiet $Name
    return $LASTEXITCODE -eq 0
}

# git выводит пути в UTF-8: без этого PowerShell испортит русские имена файлов
$consoleEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = New-Object Text.UTF8Encoding $false

$temp = Join-Path ([IO.Path]::GetTempPath()) ("void-publish-" + [guid]::NewGuid().ToString('N'))
$staging = Join-Path $temp 'files'
$tree = Join-Path $temp 'tree'
New-Item -ItemType Directory -Force $staging | Out-Null
try {
    # 1. Копия файлов клиента без служебного
    foreach ($file in Get-ChildItem -LiteralPath $Source -Recurse -File -Force) {
        $rel = $file.FullName.Substring($Source.Length + 1).Replace('\', '/')
        if ($rel -eq 'manifest.json' -or $rel -match '(^|/)\.git(/|$)') { continue }
        if ($rel -like '.vrpg/*' -and $rel -notin '.vrpg/cover.png', '.vrpg/changelog.md') { continue }
        if ($file.Length -ge 100MB) { throw "$rel больше 100 МБ: GitHub такой файл не примет" }
        $to = Join-Path $staging $rel
        New-Item -ItemType Directory -Force (Split-Path $to) | Out-Null
        Copy-Item -LiteralPath $file.FullName -Destination $to
    }
    $launch = Join-Path $staging 'launch.json'
    if (Test-Path -LiteralPath $launch) {
        $profileJson = Get-Content -LiteralPath $launch -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $profileJson.java -or -not $profileJson.mainClass -or -not $profileJson.classpath) {
            throw 'launch.json: нужны поля java, mainClass и classpath'
        }
    }

    # 2. Манифест
    $arguments = @('manifest', $staging, '--build', $Build)
    foreach ($dir in $Managed) { $arguments += @('--managed', $dir) }
    & $Vrpg @arguments
    if ($LASTEXITCODE -ne 0) { throw 'vrpg manifest завершился с ошибкой' }

    # 3. Временное рабочее дерево ветки: текущий каталог репозитория не трогается
    if (Test-GitRef "refs/heads/$Branch") {
        Invoke-Git -C $PSScriptRoot worktree add --quiet $tree $Branch
    }
    elseif (Test-GitRef "refs/remotes/origin/$Branch") {
        Invoke-Git -C $PSScriptRoot worktree add --quiet -b $Branch $tree "origin/$Branch"
    }
    else {
        Invoke-Git -C $PSScriptRoot worktree add --quiet --detach $tree HEAD
        Invoke-Git -C $tree checkout --quiet --orphan $Branch
    }
    Invoke-Git -C $tree rm -r --quiet --force --ignore-unmatch .
    Get-ChildItem -LiteralPath $staging -Force | Copy-Item -Destination $tree -Recurse -Force
    Invoke-Git -C $tree add --all --force

    # 4. В git должны попасть ровно те байты, по которым считался манифест
    foreach ($line in Invoke-Git -C $tree ls-files --stage) {
        $meta, $path = $line -split "`t", 2
        $raw = Invoke-Git -C $tree hash-object --no-filters -- $path
        if (($meta -split ' ')[1] -ne $raw) { throw "git изменил содержимое $path (проверьте .gitattributes)" }
    }

    & git -C $tree diff --cached --quiet
    if ($LASTEXITCODE -eq 0) {
        Write-Host "Ветка $Branch уже содержит эти файлы, коммит не нужен."
    }
    else {
        $revision = (Get-Content -LiteralPath (Join-Path $staging 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json).revision
        Invoke-Git -C $tree commit --quiet -m "Publish $Build $revision"
        Write-Host "Готово: ветка $Branch, ревизия $revision. Отправить: git push origin $Branch"
    }
}
finally {
    [Console]::OutputEncoding = $consoleEncoding
    if (Test-Path -LiteralPath $tree) {
        & git -C $PSScriptRoot worktree remove --force $tree
    }
    & git -C $PSScriptRoot worktree prune
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}
