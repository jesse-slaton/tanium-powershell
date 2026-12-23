@{
    RootModule           = 'AgentContract.psm1'
    ModuleVersion        = '0.1.0'
    GUID                 = 'c730ad53-65c8-418f-978c-8b04468da4a7'
    Author               = 'powershell-utilities contributors'
    Description          = 'The shared contract for scripts that an AI agent may run: one JSON document on stdout, one JSON error line on stderr, fixed exit codes, a machine-set allowed root, an item cap, and a dry run whose plan token the apply run must pass back.'
    PowerShellVersion    = '7.4'
    CompatiblePSEditions = @('Core')
    RequiredModules      = @()
    FunctionsToExport    = @('Exit-AgentContract', 'Invoke-AgentContract')
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()
}
