<#
.SYNOPSIS
    Tests of tools\import-template.ps1, on small made-up config files in the temp folder.

.DESCRIPTION
    Needs nothing installed and never touches the template packs of the repository. Exit code 0 when all pass, else 1.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\tests\import-template.tests.ps1
#>
$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'import-template.ps1'
$work = Join-Path ([IO.Path]::GetTempPath()) "zeic-import-tests-$PID"
$utf8 = New-Object System.Text.UTF8Encoding($false)
$failed = 0
$passed = 0

function Assert([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:passed++; Write-Host "  ok      $Name" }
    else { $script:failed++; Write-Host "  FAILED  $Name  $Detail" -ForegroundColor Red }
}

# A pack file in its own addons\templates_<pack> folder. $Files: pack -> config text
function New-Case([string]$Name, [hashtable]$Files) {
    $dir = Join-Path $work $Name
    foreach ($pack in $Files.Keys) {
        $folder = New-Item -ItemType Directory -Force (Join-Path $dir "addons\templates_$pack")
        [IO.File]::WriteAllText((Join-Path $folder.FullName 'CfgZEIC.hpp'), ($Files[$pack] -replace "`r?`n", "`r`n"), $utf8)
    }
    $dir
}

function New-Body([string]$Dir, [string]$Building, [string]$Entries, [string]$Mods = 'None (vanilla)') {
    $path = Join-Path $Dir "body-$([guid]::NewGuid().ToString('N')).md"
    $fence = '```'
    $body = "### Building class`n`n$Building`n`n### Category`n`nmil`n`n### Required mods`n`n$Mods`n`n### Template`n`n" +
        "${fence}cpp`nclass $Building {`n    class saved_1 {`n        objects[] = {`n            $Entries`n        };`n    };`n};`n$fence`n"
    [IO.File]::WriteAllText($path, $body, $utf8)
    $path
}

# Runs the script in a new process: its output, exit code, and the file afterwards
function Invoke-Import([string]$Dir, [string]$Pack, [string[]]$Arguments) {
    $file = Join-Path $Dir "addons\templates_$Pack\CfgZEIC.hpp"
    $ErrorActionPreference = 'Continue'
    $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $script -ConfigFile $file @Arguments 2>&1 | Out-String -Width 4000
    $code = $LASTEXITCODE
    # PowerShell wraps warnings and errors at the console width: compare without line breaks
    [pscustomobject]@{ Out = ($out -replace '\s+', ' '); Code = $code; Text = [IO.File]::ReadAllText($file) }
}

# Text of one class block (the fixtures close a building with "        };")
function Get-Block([string]$Text, [string]$Building) {
    [regex]::Match($Text, "(?s)\r\n        class $Building\b.*?(?:\{\};|\r\n        \};)").Value
}

$family = @'
class CfgZEIC {
    class mil {
        class Land_Test_V3_F {
            class vanilla_1 {
                objects[] = {
                    {"Obj_A", {1, 2, 3}, 90},
                    {"Obj_B", {4, 5, 6}, 0}
                };
            };
            class vanilla_2 {
                objects[] = {
                    {"Obj_C", {1, 1, 1}, 0}
                };
            };
        };
        class Land_Test_V1_F: Land_Test_V3_F {};
        class Land_Test_V2_F: Land_Test_V1_F {};
    };
};
'@
$one = '{"Obj_X", {1.5, 0, 0}, 10}'
$two = '{"Obj_Y", {2.5, 0, 0}, 20}'

try {
    Write-Host 'Variant goes into the class it inherits from'
    $dir = New-Case 'alias' @{ vanilla = $family }
    $r = Invoke-Import $dir 'vanilla' @('-BodyFile', (New-Body $dir 'Land_Test_V2_F' $one))
    Assert 'exit code 0' ($r.Code -eq 0) $r.Out
    Assert 'in the base, as vanilla_3' ((Get-Block $r.Text 'Land_Test_V3_F') -match 'class vanilla_3 \{\s+objects\[\] = \{\s+\{"Obj_X"')
    Assert 'the variants stay empty' ($r.Text.Contains('class Land_Test_V1_F: Land_Test_V3_F {};') -and $r.Text.Contains('class Land_Test_V2_F: Land_Test_V1_F {};'))
    Assert 'names the variants that get it' ($r.Out -match 'Variants that get it too: Land_Test_V1_F, Land_Test_V2_F')
    Assert 'only CRLF line endings' ($r.Text -notmatch '(?<!\r)\n')

    Write-Host 'Both import orders keep both templates'
    foreach ($order in @(@('Land_Test_V1_F', 'Land_Test_V3_F'), @('Land_Test_V3_F', 'Land_Test_V1_F'))) {
        $dir = New-Case "order-$($order[0])" @{ vanilla = $family }
        $null = Invoke-Import $dir 'vanilla' @('-BodyFile', (New-Body $dir $order[0] $one))
        $r = Invoke-Import $dir 'vanilla' @('-BodyFile', (New-Body $dir $order[1] $two))
        $base = Get-Block $r.Text 'Land_Test_V3_F'
        Assert "$($order[0]) first: vanilla_3 and vanilla_4 in the base" ($base -match '(?s)class vanilla_3 .*Obj_X.*class vanilla_4 .*Obj_Y') $r.Out
    }

    Write-Host '-OnlyThisVariant'
    $dir = New-Case 'only' @{ vanilla = $family }
    $r = Invoke-Import $dir 'vanilla' @('-OnlyThisVariant', '-BodyFile', (New-Body $dir 'Land_Test_V1_F' $one))
    Assert 'in the variant itself' ((Get-Block $r.Text 'Land_Test_V1_F') -match '(?s)class vanilla_3 .*Obj_X') $r.Out
    Assert 'not in the base' (-not (Get-Block $r.Text 'Land_Test_V3_F').Contains('Obj_X'))
    $r = Invoke-Import $dir 'vanilla' @('-BodyFile', (New-Body $dir 'Land_Test_V3_F' $two))
    Assert 'the base skips the number of the variant' ((Get-Block $r.Text 'Land_Test_V3_F') -match '(?s)class vanilla_4 .*Obj_Y') $r.Out
    $r = Invoke-Import $dir 'vanilla' @('-BodyFile', (New-Body $dir 'Land_Test_V3_F' $one))
    Assert 'a layout only a variant has: skipped, with a hint' ($r.Out -match 'Only that variant has it' -and $r.Out -match 'Nothing to add') $r.Out

    Write-Host 'Duplicates'
    $dir = New-Case 'duplicates' @{ vanilla = $family }
    $before = [IO.File]::ReadAllText((Join-Path $dir 'addons\templates_vanilla\CfgZEIC.hpp'))
    $r = Invoke-Import $dir 'vanilla' @('-BodyFile', (New-Body $dir 'Land_Test_V1_F' '{"Obj_A", {1, 2, 3}, 90}, {"Obj_B", {4, 5, 6}, 0}'))
    Assert 'the same layout is skipped' ($r.Out -match 'Land_Test_V3_F >> vanilla_1' -and $r.Text -ceq $before) $r.Out
    $r = Invoke-Import $dir 'vanilla' @('-BodyFile', (New-Body $dir 'Land_Test_V1_F' '{"Obj_B", {4.0, 5, 6}, 360}, {"Obj_A", {1, 2, 3}, 90}'))
    Assert 'also in another order' ($r.Out -match 'Nothing to add' -and $r.Text -ceq $before) $r.Out
    $r = Invoke-Import $dir 'vanilla' @('-BodyFile', (New-Body $dir 'Land_Test_V1_F' '{"Obj_A", {1.05, 2, 3}, 91}, {"Obj_X", {0, 0, 0}, 0}'))
    Assert 'a similar one is added with a note' ($r.Out -match 'Similar: 1 of 2 objects also in Land_Test_V3_F >> vanilla_1' -and $r.Text.Contains('vanilla_3')) $r.Out

    Write-Host 'Building in another pack'
    $empty = "class CfgZEIC {`n    class mil {`n    };`n};`n"
    $dir = New-Case 'packs' @{ vanilla = $family; cup = $empty }
    $r = Invoke-Import $dir 'cup' @('-BodyFile', (New-Body $dir 'Land_Test_V1_F' $one 'CUP Terrains'))
    Assert 'a variant there: stops and names file and base' ($r.Code -ne 0 -and $r.Out -match 'templates_vanilla\\CfgZEIC.hpp as a variant of Land_Test_V3_F') $r.Out
    Assert 'nothing written' (-not $r.Text.Contains('Obj_X'))
    $r = Invoke-Import $dir 'cup' @('-BodyFile', (New-Body $dir 'Land_Test_V3_F' $one 'CUP Terrains'))
    Assert 'a class without a parent there: added' ($r.Code -eq 0 -and (Get-Block $r.Text 'Land_Test_V3_F') -match 'class cup_1 ') $r.Out

    Write-Host 'Shifted models'
    $shifted = $family -replace 'Land_Test_V3_F', 'Land_u_House_Big_01_V1_F' -replace 'Land_Test_V1_F', 'Land_i_House_Big_01_b_blue_F' -replace 'Land_Test_V2_F', 'Land_i_House_Big_01_V1_F'
    $dir = New-Case 'shift' @{ vanilla = $shifted }
    $r = Invoke-Import $dir 'vanilla' @('-DryRun', '-BodyFile', (New-Body $dir 'Land_i_House_Big_01_b_blue_F' $one))
    Assert 'warns for the shifted variant' ($r.Out -match 'shifted by 7 to 8 cm in y') $r.Out
    Assert '-DryRun writes nothing' (-not $r.Text.Contains('Obj_X'))
    $r = Invoke-Import $dir 'vanilla' @('-DryRun', '-BodyFile', (New-Body $dir 'Land_i_House_Big_01_V1_F' $one))
    Assert 'not for the others' ($r.Out -notmatch 'shifted by') $r.Out

    Write-Host 'New building'
    $dir = New-Case 'new' @{ vanilla = $family }
    $r = Invoke-Import $dir 'vanilla' @('-BodyFile', (New-Body $dir 'Land_Another_F' $one))
    Assert 'sorted in before the others' ($r.Text.IndexOf('class Land_Another_F {') -gt 0 -and $r.Text.IndexOf('class Land_Another_F {') -lt $r.Text.IndexOf('class Land_Test_V3_F')) $r.Out

    Write-Host '-Check'
    $dir = New-Case 'check' @{ vanilla = $family }
    $r = Invoke-Import $dir 'vanilla' @('-Check')
    Assert 'clean file: exit code 0' ($r.Code -eq 0 -and $r.Out -match '0 shadowed template name\(s\), 0 duplicate layout\(s\)') $r.Out
    $bad = $family.Replace('class Land_Test_V1_F: Land_Test_V3_F {};', @'
class Land_Test_V1_F: Land_Test_V3_F {
            class vanilla_2 {
                objects[] = {
                    {"Obj_B", {4, 5, 6}, 0},
                    {"Obj_A", {1, 2, 3}, 90}
                };
            };
        };
'@)
    $dir = New-Case 'check-bad' @{ vanilla = $bad }
    $r = Invoke-Import $dir 'vanilla' @('-Check')
    Assert 'finds the replaced name, exit code 1' ($r.Code -eq 1 -and $r.Out -match 'Land_Test_V1_F >> vanilla_2 replaces the one of Land_Test_V3_F') $r.Out
    Assert 'finds the reordered duplicate' ($r.Out -match 'Land_Test_V1_F >> vanilla_2 = Land_Test_V3_F >> vanilla_1') $r.Out
} finally {
    if (Test-Path $work) { Remove-Item $work -Recurse -Force }
}

Write-Host ''
Write-Host "$passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
