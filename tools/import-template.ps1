<#
.SYNOPSIS
    Merges a "Template submission" issue into the matching addons\templates_*\CfgZEIC.hpp.

.DESCRIPTION
    Reads the issue body (gh issue view <n> --json body), takes the category and the required mods
    from the form and the template from the pasted config, and adds it to the template pack of its
    heaviest dependency:

        None (vanilla) -> templates_vanilla       CUP -> templates_cup      GM    -> templates_gm
        SOG            -> templates_sog           WS  -> templates_ws       OPTRE -> templates_optre

    Building variants share their templates by inheritance (class Land_X_V2_F: Land_X_V1_F {};). A template
    for such an empty variant goes into the class it inherits from, so every variant gets it.
    -OnlyThisVariant adds it to the named variant alone.

    Existing templates are never changed. Every new template gets the pack's tag plus the next free
    number in that building and all its variants (vanilla_3, cup_2, ...), the building class is created if
    needed (sorted in), and a layout that is already there is skipped, also with its objects in another order.
    A layout that shares half of its objects or more with an existing one is added, with a note.
    Only the objects[] entries are taken over, and every entry must look like {"Class", {x, y, z}, dir} or
    {"Class", {x, y, z}, dir, {x, y, z}}: anything else in the paste stops the script.

    The script only edits the file. Review the diff, test in game and commit yourself
    (steps: CONTRIBUTING.md, "Merging submissions").

.PARAMETER Issue
    Number of the submission issue (read with gh, needs gh auth login).

.PARAMETER BodyFile
    Read the issue body from a file instead (for tests, or an issue copied by hand).

.PARAMETER Pack
    Force the pack (vanilla, cup, gm, sog, ws, optre), for example when the form names two mods.

.PARAMETER OnlyThisVariant
    Add the template to the named building class itself, not to the class it inherits from.

.PARAMETER ConfigFile
    Work on this file instead of addons\templates_<pack>\CfgZEIC.hpp (for tests, or a copy).

.PARAMETER DryRun
    Show what would be added without writing the file.

.PARAMETER Check
    Import nothing. Look through all template packs (or -ConfigFile) for template names that replace an
    inherited template, and for the same layout twice in a building. Exit code 1 when a name is replaced.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\import-template.ps1 -Issue 123

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\import-template.ps1 -BodyFile body.md -DryRun

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\import-template.ps1 -Check
#>
[CmdletBinding(DefaultParameterSetName = 'Issue')]
param (
    [Parameter(ParameterSetName = 'Issue', Mandatory = $true, Position = 0)]
    [int]$Issue,

    [Parameter(ParameterSetName = 'File', Mandatory = $true)]
    [string]$BodyFile,

    [Parameter(ParameterSetName = 'Check', Mandatory = $true)]
    [switch]$Check,

    [string]$Repo = 'CVO-Org/ZEIC',

    [ValidateSet('vanilla', 'cup', 'gm', 'sog', 'ws', 'optre')]
    [string]$Pack,

    [string]$ConfigFile,

    [switch]$OnlyThisVariant,

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$packs = @('vanilla', 'cup', 'gm', 'sog', 'ws', 'optre')

# Variants whose model sits elsewhere than the rest of their family: a template made in one of them is off in the
# others. Measured in game from the building positions and door triggers.
$knownShifts = @(
    @{ Variants = '^Land_i_House_Big_01_b_\w+_F$'; Others = '^Land_(u_House_Big_01_V1|i_House_Big_01_V\d)_F$'; Shift = '7 to 8 cm in y' }
)

# ---------------------------------------------------------------- config parser

function New-ConfigNode([string]$Name, [string]$Base, [int]$Start, $Parent) {
    [pscustomobject]@{
        Name       = $Name
        Base       = $Base
        Start      = $Start   # index of "class"
        Open       = -1       # index of "{", -1 for "class X;"
        Close      = -1       # index of the matching "}"
        Parent     = $Parent
        Children   = New-Object System.Collections.Generic.List[object]
        HasObjects = $false
    }
}

# Class tree of a config text. Braces in strings and comments don't count, array braces are matched but not kept.
function Read-ConfigTree([string]$Text) {
    $tree = New-ConfigNode '' '' 0 $null
    $tree.Close = $Text.Length
    $stack = New-Object System.Collections.Stack
    $stack.Push($tree)
    $pattern = '//[^\n]*|/\*.*?\*/|"(?:[^"]|"")*"|\bclass\s+(\w+)\s*(?::\s*(\w+))?\s*([{;])|\bobjects\[\]\s*=|[{}]'
    foreach ($m in [regex]::Matches($Text, $pattern, 'Singleline')) {
        $v = $m.Value
        if ($v.StartsWith('//') -or $v.StartsWith('/*') -or $v.StartsWith('"')) { continue }
        $top = $stack.Peek()
        if ($m.Groups[1].Success) {
            if ($top -isnot [pscustomobject]) { throw "Class $($m.Groups[1].Value) inside an array." }
            $node = New-ConfigNode $m.Groups[1].Value $m.Groups[2].Value $m.Index $top
            $top.Children.Add($node)
            if ($m.Groups[3].Value -eq '{') {
                $node.Open = $m.Index + $m.Length - 1
                $stack.Push($node)
            } else {
                $node.Close = $m.Index + $m.Length - 1
            }
        } elseif ($v.StartsWith('objects')) {
            if ($top -is [pscustomobject]) { $top.HasObjects = $true }
        } elseif ($v -eq '{') {
            $stack.Push('array')
        } else {
            if ($stack.Count -le 1) { throw "Unbalanced '}' at character $($m.Index)." }
            $closed = $stack.Pop()
            if ($closed -is [pscustomobject]) { $closed.Close = $m.Index }
        }
    }
    if ($stack.Count -ne 1) { throw "Unbalanced '{': $($stack.Count - 1) not closed." }
    $tree
}

function Find-Child($Node, [string]$Name) {
    $Node.Children | Where-Object { $_.Name -eq $Name } | Select-Object -First 1   # -eq ignores case, like Arma
}

function Get-AllNodes($Node) {
    foreach ($child in $Node.Children) { $child; Get-AllNodes $child }
}

# Object entries of a template body, checked and in one canonical form. $null when the body has anything else.
$number = '-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?'
$entryPattern = "\{\s*""([\w-]+)""\s*,\s*\{\s*($number)\s*,\s*($number)\s*,\s*($number)\s*\}\s*(?:,\s*($number)\s*)?(?:,\s*\{\s*($number)\s*,\s*($number)\s*,\s*($number)\s*\}\s*)?\}"
function Get-ObjectEntries([string]$Body) {
    $bodyNoComments = [regex]::Replace($Body, '//[^\n]*|/\*.*?\*/', '', 'Singleline')
    $entries = @()
    foreach ($m in [regex]::Matches($bodyNoComments, $entryPattern)) {
        $g = $m.Groups
        $entry = '{"' + $g[1].Value + '", {' + $g[2].Value + ', ' + $g[3].Value + ', ' + $g[4].Value + '}'
        $dir = $g[5].Value; if (-not $dir) { $dir = '0' }
        $entry += ', ' + $dir
        if ($g[6].Success) { $entry += ', {' + $g[6].Value + ', ' + $g[7].Value + ', ' + $g[8].Value + '}' }
        $entries += $entry + '}'
    }
    $rest = [regex]::Replace($bodyNoComments, $entryPattern, '') -replace '[\s,]', ''
    if ($rest -ne 'objects[]={};') { return $null }
    , $entries
}

# The numbers of canonical entries: class (lower case) and x, y, z, dir, rotX, rotY, rotZ. With a rotation, dir is not used.
function Get-EntryValues([string[]]$Entries) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    foreach ($entry in $Entries) {
        $g = [regex]::Match($entry, $entryPattern).Groups
        $v = foreach ($i in 2..8) { if ($g[$i].Success) { [double]::Parse($g[$i].Value, $inv) } else { 0.0 } }
        if ($g[6].Success) { $v[3] = 0.0 }
        foreach ($i in 3..6) { $v[$i] = (($v[$i] % 360) + 360) % 360 }
        [pscustomobject]@{ Class = $g[1].Value.ToLowerInvariant(); V = $v }
    }
}

# One string per layout: the same objects in another order, or 2.0 instead of 2, give the same key
function Get-LayoutKey([string[]]$Entries) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $keys = [string[]]@(Get-EntryValues $Entries | ForEach-Object {
        $_.Class + ' ' + (($_.V | ForEach-Object { $_.ToString('R', $inv) }) -join ' ')
    })
    [Array]::Sort($keys, [StringComparer]::Ordinal)
    $keys -join '|'
}

# How many objects of $Entries are also in $Other: same class, within 6 cm and 2 degrees
function Get-NearCount([string[]]$Entries, [string[]]$Other) {
    $byClass = @{}
    foreach ($o in Get-EntryValues $Other) {
        if (-not $byClass.ContainsKey($o.Class)) { $byClass[$o.Class] = New-Object System.Collections.Generic.List[object] }
        $byClass[$o.Class].Add($o.V)
    }
    $count = 0
    foreach ($e in Get-EntryValues $Entries) {
        if (-not $byClass.ContainsKey($e.Class)) { continue }
        foreach ($v in $byClass[$e.Class]) {
            $near = $true
            foreach ($i in 0..2) { if ([Math]::Abs($e.V[$i] - $v[$i]) -ge 0.06) { $near = $false } }
            foreach ($i in 3..6) {
                $d = [Math]::Abs($e.V[$i] - $v[$i])
                if ([Math]::Min($d, 360 - $d) -ge 2) { $near = $false }
            }
            if ($near) { $count++; break }
        }
    }
    $count
}

# The building and the classes it inherits from, itself first
function Get-Chain($Category, $Building) {
    $chain = @()
    $node = $Building
    while ($node -and $chain -notcontains $node) {
        $chain += $node
        $node = if ($node.Base) { Find-Child $Category $node.Base } else { $null }
    }
    $chain
}

# Every class that inherits from $Building, directly or not
function Get-Heirs($Category, $Building) {
    $heirs = @()
    $parents = @($Building.Name)
    while ($parents) {
        $next = @($Category.Children | Where-Object { $_.Base -and $parents -contains $_.Base -and $heirs -notcontains $_ -and $_ -ne $Building })
        $heirs += $next
        $parents = @($next | ForEach-Object { $_.Name })
    }
    $heirs
}

# The templates a class holds itself. Entries is $null when the body has anything but plain objects[] entries.
function Get-OwnTemplates([string]$Text, $Building) {
    foreach ($tpl in $Building.Children) {
        $entries = $null
        if ($tpl.Open -ge 0) { $entries = Get-ObjectEntries $Text.Substring($tpl.Open + 1, $tpl.Close - $tpl.Open - 1) }
        [pscustomobject]@{ Building = $Building.Name; Name = $tpl.Name; Entries = $entries }
    }
}

# ---------------------------------------------------------------- -Check

if ($Check) {
    $files = if ($ConfigFile) { @(Get-Item $ConfigFile) } else { @(Get-Item (Join-Path $root 'addons\templates_*\CfgZEIC.hpp')) }
    $shadowed = 0
    $duplicates = 0
    foreach ($file in $files) {
        $text = [IO.File]::ReadAllText($file.FullName)
        $cfg = Find-Child (Read-ConfigTree $text) 'CfgZEIC'
        if (-not $cfg) { Write-Warning "$($file.FullName) has no class CfgZEIC."; continue }
        foreach ($cat in $cfg.Children) {
            foreach ($building in ($cat.Children | Where-Object { $_.Children.Count -gt 0 })) {
                $where = "$(Split-Path $file.DirectoryName -Leaf): $($cat.Name) >> $($building.Name)"
                $seen = @{}
                $layouts = @{}
                # from the top of the chain down, only what this class itself holds is reported
                $chain = @(Get-Chain $cat $building)
                [Array]::Reverse($chain)
                foreach ($node in $chain) {
                    foreach ($tpl in Get-OwnTemplates $text $node) {
                        $own = $node -eq $building
                        if ($own -and $seen.ContainsKey($tpl.Name)) {
                            $shadowed++
                            Write-Host "Shadowed name:    $where >> $($tpl.Name) replaces the one of $($seen[$tpl.Name])"
                        }
                        $seen[$tpl.Name] = $node.Name
                        if (-not $tpl.Entries) { continue }
                        $key = Get-LayoutKey $tpl.Entries
                        if ($own -and $layouts.ContainsKey($key)) {
                            $duplicates++
                            Write-Host "Duplicate layout: $where >> $($tpl.Name) = $($layouts[$key])"
                        }
                        $layouts[$key] = "$($node.Name) >> $($tpl.Name)"
                    }
                }
            }
        }
    }
    Write-Host "$($files.Count) file(s): $shadowed shadowed template name(s), $duplicates duplicate layout(s)."
    if ($shadowed -gt 0) { exit 1 }
    exit 0
}

# ---------------------------------------------------------------- read the issue

if ($PSCmdlet.ParameterSetName -eq 'Issue') {
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $json = gh issue view $Issue --repo $Repo --json body,state,labels,title
    if ($LASTEXITCODE -ne 0) { throw "gh issue view $Issue failed (gh auth login?)" }
    $issueData = ($json -join "`n") | ConvertFrom-Json
    if ($issueData.state -ne 'OPEN') { Write-Warning "Issue #$Issue is $($issueData.state)." }
    if (-not ($issueData.labels | Where-Object { $_.name -eq 'template submission' })) {
        Write-Warning "Issue #$Issue has no 'template submission' label."
    }
    $body = $issueData.body
    $source = "#$Issue"
} else {
    $body = [IO.File]::ReadAllText((Resolve-Path $BodyFile))
    $source = Split-Path $BodyFile -Leaf
}
$body = $body -replace "`r`n", "`n"

# Issue forms render every field as "### Label" followed by the value ("_No response_" when empty)
$sections = @{}
foreach ($part in ([regex]::Split("`n" + $body, '\n### ') | Select-Object -Skip 1)) {
    $nl = $part.IndexOf("`n")
    if ($nl -lt 0) { $sections[$part.Trim()] = ''; continue }
    $value = $part.Substring($nl + 1).Trim()
    if ($value -eq '_No response_') { $value = '' }
    $sections[$part.Substring(0, $nl).Trim()] = $value
}

foreach ($field in 'Building class', 'Category', 'Required mods', 'Template') {
    if (-not $sections[$field]) { throw "The issue has no '$field' field. Is it a Template submission?" }
}

$config = $sections['Template']
$fence = [regex]::Match($config, '(?s)```[\w+-]*\n(.*?)\n?```')
if ($fence.Success) { $config = $fence.Groups[1].Value }

$category = $sections['Category'].Trim()
if ($category -notmatch '^\w+$') { throw "Category '$category' is not a class name." }

# ---------------------------------------------------------------- the submitted templates

$submission = Read-ConfigTree $config
$submitted = @(Get-AllNodes $submission | Where-Object { $_.HasObjects })
if ($submitted.Count -eq 0) { throw 'The pasted config has no template (a class with objects[]).' }

$templates = foreach ($node in $submitted) {
    if (-not $node.Parent.Name) { throw "Template $($node.Name) is not inside a building class." }
    if ($node.Children.Count -gt 0) { throw "Template $($node.Name) has subclasses." }
    $entries = Get-ObjectEntries $config.Substring($node.Open + 1, $node.Close - $node.Open - 1)
    if ($null -eq $entries) { throw "Template $($node.Name) has more than objects[] entries, or an entry that doesn't parse. Check it by hand." }
    if ($entries.Count -eq 0) { throw "Template $($node.Name) has no objects." }
    [pscustomobject]@{ Building = $node.Parent.Name; Name = $node.Name; Entries = $entries }
}

$formBuilding = $sections['Building class'].Trim()
foreach ($t in $templates) {
    if ($t.Building -ne $formBuilding) { Write-Warning "The form says building '$formBuilding', the config '$($t.Building)'. Using the config." }
}

# ---------------------------------------------------------------- the pack

# Mods from the form and from the "// Required mods:" line of the paste: the heaviest one decides
$modText = $sections['Required mods']
$header = [regex]::Match($config, '//\s*Required mods:\s*([^\n]*)')
if ($header.Success) { $modText += ', ' + $header.Groups[1].Value }

$needs = @()
$others = @()
foreach ($mod in ($modText -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) {
    $key = ($mod -split '[\s(:]')[0].ToLowerInvariant()
    if ($key -eq 'none') { continue }
    if ($packs -contains $key) { if ($needs -notcontains $key) { $needs += $key } } else { $others += $mod }
}

if (-not $Pack) {
    if ($others.Count -gt 0) { throw "Required mods without a pack: $($others -join ', '). Decide by hand, or pass -Pack." }
    if ($needs.Count -gt 1) { throw "The template needs $($needs -join ' and '). There is no combined pack: decide by hand, or pass -Pack." }
    $Pack = 'vanilla'
    if ($needs.Count -eq 1) { $Pack = $needs[0] }
} elseif ($needs.Count -gt 0 -and $needs -notcontains $Pack) {
    Write-Warning "Using -Pack $Pack, but the submission names: $($needs -join ', ')."
}

$target = if ($ConfigFile) { $ConfigFile } else { Join-Path $root "addons\templates_$Pack\CfgZEIC.hpp" }
if (-not (Test-Path $target)) { throw "$target not found." }
$target = (Resolve-Path $target).ProviderPath

# The other packs, to see whether one of them has the building: next to a -ConfigFile in a templates_* folder, else the repo's
$addons = Join-Path $root 'addons'
if ((Split-Path (Split-Path $target) -Leaf) -like 'templates_*') { $addons = Split-Path (Split-Path $target) }
$otherPacks = @(Get-Item (Join-Path $addons 'templates_*\CfgZEIC.hpp') | Where-Object {
    $_.FullName -ne $target -and $_.Directory.Name -ne "templates_$Pack"
})

# ---------------------------------------------------------------- merge

$utf8 = New-Object System.Text.UTF8Encoding($false)
$text = [IO.File]::ReadAllText($target)
$nl = "`n"
if ($text.Contains("`r`n")) { $nl = "`r`n" }

function Get-LineStart([string]$Text, [int]$Index) { $Text.LastIndexOf("`n", [Math]::Max($Index - 1, 0)) + 1 }

function Format-Template([string]$Name, [string[]]$Entries, [string]$Indent) {
    $lines = @("$Indent    class $Name {", "$Indent        objects[] = {")
    for ($i = 0; $i -lt $Entries.Count; $i++) {
        $comma = ''; if ($i -lt $Entries.Count - 1) { $comma = ',' }
        $lines += "$Indent            $($Entries[$i])$comma"
    }
    $lines += "$Indent        };", "$Indent    };"
    $lines
}

$added = @()
foreach ($t in $templates) {
    $tree = Read-ConfigTree $text
    $cfg = Find-Child $tree 'CfgZEIC'
    if (-not $cfg) { throw "$target has no class CfgZEIC." }
    $cat = Find-Child $cfg $category
    $building = $null
    if ($cat) { $building = Find-Child $cat $t.Building }

    # Without the class here, a second definition without its parent would cut it off from the templates it inherits
    if (-not $building) {
        foreach ($file in $otherPacks) {
            $otherCfg = Find-Child (Read-ConfigTree ([IO.File]::ReadAllText($file.FullName))) 'CfgZEIC'
            $otherCat = if ($otherCfg) { Find-Child $otherCfg $category } else { $null }
            $other = if ($otherCat) { Find-Child $otherCat $t.Building } else { $null }
            if ($other -and $other.Base) {
                throw "$category >> $($t.Building) is defined in $($file.Directory.Name)\$($file.Name) as a variant of $($other.Base). A second definition in templates_$Pack would replace that parent: add the template by hand, to $($other.Base)."
            }
        }
    }

    # Where it goes: an empty variant ("class X: Y {};") passes it on to the class that holds the templates
    $chain = @(if ($building) { Get-Chain $cat $building })
    $family = @()
    if ($building) {
        $top = $chain[-1]
        if ($top.Base) { throw "$category >> $($top.Name) inherits from $($top.Base), which is not in $target. Add the template by hand." }
        $family = @($top) + @(Get-Heirs $cat $top)
        if (-not $OnlyThisVariant -and $building.Base -and $building.Children.Count -eq 0) {
            $building = $chain | Where-Object { $_.Children.Count -gt 0 } | Select-Object -First 1
            if (-not $building) { $building = $top }
        }
        if ($building.Open -lt 0) { throw "$category >> $($building.Name) is only declared in $target, without a body. Add the template by hand." }
    }
    $into = if ($building) { $building.Name } else { $t.Building }

    # The templates of the whole family: a number that is free in one variant only would replace another's template
    $existing = @(foreach ($node in $family) { Get-OwnTemplates $text $node })
    $inherited = @(if ($building) { Get-Chain $cat $building | ForEach-Object { $_.Name } })
    $key = Get-LayoutKey $t.Entries
    $same = $existing | Where-Object { $_.Entries -and (-not $OnlyThisVariant -or $inherited -contains $_.Building) } |
        Where-Object { $_.Entries.Count -eq $t.Entries.Count -and (Get-LayoutKey $_.Entries) -eq $key } | Select-Object -First 1
    if ($same) {
        $hint = ''
        if ($inherited -notcontains $same.Building) { $hint = " Only that variant has it: to give it to all of them, move it to $into by hand." }
        Write-Warning "$category >> $($t.Building): the same layout is already in templates_$Pack ($($same.Building) >> $($same.Name)), skipped ($($t.Name)).$hint"
        continue
    }

    if ($into -ne $t.Building) {
        Write-Host "$($t.Building) inherits from $into, the template goes there."
        foreach ($shift in $knownShifts) {
            if ($t.Building -match $shift.Variants -and $into -match $shift.Others) {
                Write-Warning "The model of $($t.Building) is shifted by $($shift.Shift) against $($into): the template will be off by that in the other variants. Correct the positions, or use -OnlyThisVariant."
            }
        }
    }
    if ($building) {
        $heirs = @(Get-Heirs $cat $building | ForEach-Object { $_.Name })
        if ($heirs) { Write-Host "Variants that get it too: $($heirs -join ', ')" }
    }
    foreach ($old in ($existing | Where-Object { $_.Entries })) {
        $near = Get-NearCount $t.Entries $old.Entries
        if ($near * 2 -ge $t.Entries.Count) { Write-Host "Similar: $near of $($t.Entries.Count) objects also in $($old.Building) >> $($old.Name)" }
    }

    $n = 1
    foreach ($name in ($existing | ForEach-Object { $_.Name })) {
        if ($name -match "^$Pack`_(\d+)$" -and [int]$Matches[1] -ge $n) { $n = [int]$Matches[1] + 1 }
    }
    $newName = "$Pack`_$n"

    if (-not $cat) {
        Write-Warning "templates_$Pack has no category '$category' yet, it is created. Is the category defined somewhere (addons/core/CfgZEIC.hpp)?"
        $at = Get-LineStart $text $cfg.Close
        $block = @("    class $category {", "        class $($t.Building) {") + (Format-Template $newName $t.Entries '        ') + @('        };', '    };')
    } elseif (-not $building) {
        # Sorted in among the buildings with their own templates, before the inheriting ones
        $siblings = $cat.Children.ToArray()
        $next = $siblings | Where-Object { -not $_.Base -and [string]::Compare($_.Name, $t.Building, [StringComparison]::OrdinalIgnoreCase) -gt 0 } | Select-Object -First 1
        if (-not $next) { $next = $siblings | Where-Object { $_.Base } | Select-Object -First 1 }
        if ($next) { $at = Get-LineStart $text $next.Start } else { $at = Get-LineStart $text $cat.Close }
        $block = @("        class $($t.Building) {") + (Format-Template $newName $t.Entries '        ') + @('        };')
    } else {
        $at = Get-LineStart $text $building.Close
        $block = Format-Template $newName $t.Entries '        '
        if ($text.Substring($at, $building.Close - $at).Trim()) {
            # "class X: Y {};" on one line: open it up
            if ($text.Substring($building.Open + 1, $building.Close - $building.Open - 1).Trim()) {
                throw "$category >> $into in $target has an unusual layout, add $newName by hand."
            }
            $inner = (@('{') + $block + @('        }')) -join $nl
            $text = $text.Substring(0, $building.Open) + $inner + $text.Substring($building.Close + 1)
            $added += "$category >> $into >> $newName"
            if ($DryRun) { Write-Host ($block -join "`n") }
            continue
        }
    }

    $text = $text.Insert($at, (($block -join $nl) + $nl))
    $added += "$category >> $into >> $newName"
    if ($DryRun) { Write-Host ($block -join "`n") }
}

if ($added.Count -eq 0) { Write-Host 'Nothing to add.'; return }

$relative = if ($ConfigFile) { $target } else { "addons\templates_$Pack\CfgZEIC.hpp" }
if ($DryRun) {
    Write-Host "Dry run, $relative not written. Would add from ${source}:"
} else {
    [IO.File]::WriteAllText($target, $text, $utf8)
    Write-Host "Added to $relative from ${source}:"
}
$added | ForEach-Object { Write-Host "  $_" }
if (-not $DryRun) {
    Write-Host ''
    Write-Host 'Next: review "git diff", run "hemtt check", test it in game, then commit (CONTRIBUTING.md, "Merging submissions").'
}
