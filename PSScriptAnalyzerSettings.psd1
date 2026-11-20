@{
    ExcludeRules = @(
        # Colored console output is the intended user interface.
        'PSAvoidUsingWriteHost',
        # Internal functions do not support -WhatIf or -Confirm.
        'PSUseShouldProcessForStateChangingFunctions'
    )

    Rules        = @{
        # Formatting: CodeFormattingOTBS preset
        PSPlaceOpenBrace           = @{
            Enable             = $true
            OnSameLine         = $true
            NewLineAfter       = $true
            IgnoreOneLineBlock = $true
        }

        PSPlaceCloseBrace          = @{
            Enable             = $true
            NewLineAfter       = $false
            IgnoreOneLineBlock = $true
            NoEmptyLineBefore  = $false
        }

        PSUseConsistentIndentation = @{
            Enable              = $true
            Kind                = 'space'
            PipelineIndentation = 'IncreaseIndentationForFirstPipeline'
            IndentationSize     = 4
        }

        PSUseConsistentWhitespace  = @{
            Enable                                  = $true
            CheckInnerBrace                         = $true
            CheckOpenBrace                          = $true
            CheckOpenParen                          = $true
            CheckOperator                           = $true
            CheckPipe                               = $true
            CheckPipeForRedundantWhitespace         = $false
            CheckSeparator                          = $true
            CheckParameter                          = $false
            IgnoreAssignmentOperatorInsideHashTable = $true
        }

        PSAlignAssignmentStatement = @{
            Enable         = $true
            CheckHashtable = $true
        }

        PSUseCorrectCasing         = @{
            Enable = $true
        }

        PSUseCompatibleSyntax      = @{
            Enable         = $true
            TargetVersions = @('7.6')
        }

        # PSScriptAnalyzer ships no 7.6 profile. 7.0 is the newest Windows profile.
        PSUseCompatibleCommands    = @{
            Enable         = $true
            TargetProfiles = @('win-8_x64_10.0.17763.0_7.0.0_x64_3.1.2_core')
        }
    }
}
