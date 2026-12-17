# Copy this file to azure-resources.ps1 (git-ignored) and fill in your Azure resource names.
# smoke-test.ps1 and demo-warning.ps1 read these values. No keys go here: the scripts
# look up the function key with the Azure CLI (run "az login" first).

$ResourceGroup       = '<resource-group>'
$FunctionApp         = '<function-app-name>'
$ServiceBusNamespace = '<service-bus-namespace>'
$AppInsights         = '<application-insights-name>'
