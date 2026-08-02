using System.ComponentModel;
using System.Diagnostics;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MaGoPerformance;

public sealed partial class MainPage : Page
{
    private static readonly string DataRoot = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
        "MaGoPerformance");
    private static readonly string WorkerPath = Path.Combine(
        AppContext.BaseDirectory, "Scripts", "MaGoPerformance.ps1");

    public MainPage()
    {
        InitializeComponent();
    }

    private void Page_Loaded(object sender, RoutedEventArgs e)
    {
        DeviceText.Text = $"Windows {Environment.OSVersion.Version} • {Environment.ProcessorCount} processadores lógicos • backup em {Path.Combine(DataRoot, "Backups")}";
        if (!File.Exists(WorkerPath))
        {
            ShowStatus("O mecanismo de aplicação não foi encontrado nesta instalação.", InfoBarSeverity.Error);
        }
        RefreshBackupState();
    }

    private async void ApplyButton_Click(object sender, RoutedEventArgs e)
    {
        var categories = GetSelectedCategories();
        if (categories.Count == 0)
        {
            ShowStatus("Selecione pelo menos uma categoria.", InfoBarSeverity.Warning);
            return;
        }

        if (ExperimentalCheckBox.IsChecked == true)
        {
            var confirmation = new ContentDialog
            {
                XamlRoot = XamlRoot,
                Title = "Aplicar ajustes experimentais?",
                Content = "MPO, HDCP, TCP, propriedades do adaptador e agrupamento de serviços podem piorar estabilidade, rede, vídeo protegido ou isolamento de falhas. O backup permitirá voltar ao estado anterior.",
                PrimaryButtonText = "Aplicar mesmo assim",
                CloseButtonText = "Cancelar",
                DefaultButton = ContentDialogButton.Close
            };
            if (await confirmation.ShowAsync() != ContentDialogResult.Primary)
            {
                return;
            }
        }

        await RunWorkerAsync("Apply", categories);
    }

    private async void RestoreButton_Click(object sender, RoutedEventArgs e)
    {
        var confirmation = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = "Restaurar o último backup?",
            Content = "O app devolverá os valores, tipos, plano de energia e recursos ao estado exato anterior à última aplicação concluída. A otimização física dos discos não pode ser desfeita.",
            PrimaryButtonText = "Restaurar",
            CloseButtonText = "Cancelar",
            DefaultButton = ContentDialogButton.Close
        };
        if (await confirmation.ShowAsync() == ContentDialogResult.Primary)
        {
            await RunWorkerAsync("Restore", []);
        }
    }

    private void OpenBackupsButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (!Directory.Exists(DataRoot))
            {
                ShowStatus("Ainda não existe backup. A pasta será criada na primeira aplicação.", InfoBarSeverity.Informational);
                return;
            }

            Process.Start(new ProcessStartInfo
            {
                FileName = "explorer.exe",
                ArgumentList = { DataRoot },
                UseShellExecute = true
            });
        }
        catch (Exception ex)
        {
            ShowStatus($"Não foi possível abrir os backups: {ex.Message}", InfoBarSeverity.Error);
        }
    }

    private List<string> GetSelectedCategories()
    {
        var categories = new List<string>();
        if (RecommendedCheckBox.IsChecked == true) categories.Add("Recommended");
        if (MaximumCheckBox.IsChecked == true) categories.Add("Maximum");
        if (VisualGamingCheckBox.IsChecked == true) categories.Add("VisualGaming");
        if (ExperimentalCheckBox.IsChecked == true) categories.Add("Experimental");
        if (MaintenanceCheckBox.IsChecked == true) categories.Add("Maintenance");
        return categories;
    }

    private async Task RunWorkerAsync(string operation, IReadOnlyCollection<string> categories)
    {
        SetBusy(true, operation == "Apply" ? "Aplicando…" : "Restaurando…");
        var operationId = Guid.NewGuid().ToString("N");
        var resultPath = Path.Combine(DataRoot, "Operations", $"{operationId}.json");
        var liveLogPath = Path.Combine(DataRoot, "Operations", $"{operationId}.log");

        try
        {
            if (!File.Exists(WorkerPath))
            {
                throw new FileNotFoundException("O mecanismo de aplicação não foi encontrado.", WorkerPath);
            }

            var sid = WindowsIdentity.GetCurrent().User?.Value
                ?? throw new InvalidOperationException("Não foi possível identificar o usuário atual.");
            var powershell = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.System),
                "WindowsPowerShell", "v1.0", "powershell.exe");

            var startInfo = new ProcessStartInfo
            {
                FileName = powershell,
                UseShellExecute = true,
                Verb = "runas",
                WindowStyle = ProcessWindowStyle.Hidden,
                WorkingDirectory = AppContext.BaseDirectory
            };
            startInfo.ArgumentList.Add("-NoLogo");
            startInfo.ArgumentList.Add("-NoProfile");
            startInfo.ArgumentList.Add("-ExecutionPolicy");
            startInfo.ArgumentList.Add("Bypass");
            startInfo.ArgumentList.Add("-File");
            startInfo.ArgumentList.Add(WorkerPath);
            startInfo.ArgumentList.Add("-Operation");
            startInfo.ArgumentList.Add(operation);
            startInfo.ArgumentList.Add("-OperationId");
            startInfo.ArgumentList.Add(operationId);
            startInfo.ArgumentList.Add("-UserSid");
            startInfo.ArgumentList.Add(sid);
            if (categories.Count > 0)
            {
                startInfo.ArgumentList.Add("-Categories");
                startInfo.ArgumentList.Add(string.Join(',', categories));
            }

            using var process = Process.Start(startInfo)
                ?? throw new InvalidOperationException("O processo elevado não foi iniciado.");
            while (!process.HasExited)
            {
                await Task.Delay(500);
                if (File.Exists(liveLogPath))
                {
                    try
                    {
                        LogTextBox.Text = await ReadTailAsync(liveLogPath, 30000);
                    }
                    catch (IOException)
                    {
                        // O worker pode estar escrevendo no mesmo instante; tenta novamente no próximo ciclo.
                    }
                }
                process.Refresh();
            }

            if (!File.Exists(resultPath))
            {
                throw new InvalidOperationException($"A operação terminou com código {process.ExitCode}, mas não produziu um relatório.");
            }

            var json = await File.ReadAllTextAsync(resultPath);
            using var result = JsonDocument.Parse(json);
            var root = result.RootElement;
            var success = GetBoolean(root, "Success", "success");
            var message = GetString(root, "Message", "message") ?? "Operação concluída.";
            var logPath = GetString(root, "LogPath", "logPath");
            var requiresRestart = GetBoolean(root, "RequiresRestart", "requiresRestart");

            if (!string.IsNullOrWhiteSpace(logPath) && File.Exists(logPath))
            {
                var log = await File.ReadAllTextAsync(logPath);
                LogTextBox.Text = log.Length > 30000 ? log[^30000..] : log;
            }
            else
            {
                LogTextBox.Text = JsonSerializer.Serialize(root, new JsonSerializerOptions { WriteIndented = true });
            }

            ShowStatus(
                requiresRestart ? $"{message} Reinicie o computador para concluir." : message,
                success ? InfoBarSeverity.Success : InfoBarSeverity.Error);

            if (success && operation == "Apply" && categories.Contains("Maintenance"))
            {
                try
                {
                    RestartCurrentSessionExplorer();
                }
                catch (Exception ex)
                {
                    LogTextBox.Text += $"{Environment.NewLine}Explorer da sessão atual não foi reiniciado: {ex.Message}";
                    ShowStatus($"{message} O Explorer não pôde ser reiniciado automaticamente.", InfoBarSeverity.Warning);
                }
            }
        }
        catch (Win32Exception ex) when (ex.NativeErrorCode == 1223)
        {
            ShowStatus("A solicitação de administrador foi cancelada; nada foi alterado.", InfoBarSeverity.Warning);
        }
        catch (Exception ex)
        {
            ShowStatus(ex.Message, InfoBarSeverity.Error);
            LogTextBox.Text = ex.ToString();
        }
        finally
        {
            SetBusy(false, "Pronto");
            RefreshBackupState();
        }
    }

    private static string? GetString(JsonElement element, params string[] names)
    {
        foreach (var name in names)
        {
            if (element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String)
            {
                return value.GetString();
            }
        }
        return null;
    }

    private static bool GetBoolean(JsonElement element, params string[] names)
    {
        foreach (var name in names)
        {
            if (element.TryGetProperty(name, out var value) && value.ValueKind is JsonValueKind.True or JsonValueKind.False)
            {
                return value.GetBoolean();
            }
        }
        return false;
    }

    private static async Task<string> ReadTailAsync(string path, int maximumCharacters)
    {
        var text = await File.ReadAllTextAsync(path);
        return text.Length > maximumCharacters ? text[^maximumCharacters..] : text;
    }

    private static void RestartCurrentSessionExplorer()
    {
        var currentSession = Process.GetCurrentProcess().SessionId;
        foreach (var explorer in Process.GetProcessesByName("explorer"))
        {
            using (explorer)
            {
                if (explorer.SessionId == currentSession)
                {
                    explorer.Kill(entireProcessTree: false);
                    explorer.WaitForExit(5000);
                }
            }
        }
        Process.Start(new ProcessStartInfo
        {
            FileName = "explorer.exe",
            UseShellExecute = true
        });
    }

    private void RefreshBackupState()
    {
        try
        {
            var backupRoot = Path.Combine(DataRoot, "Backups");
            var count = Directory.Exists(backupRoot)
                ? Directory.EnumerateDirectories(backupRoot).Count()
                : 0;
            RestoreButton.IsEnabled = count > 0;
            if (count > 0 && StatusInfoBar.Severity == InfoBarSeverity.Informational)
            {
                StatusInfoBar.Message = $"{count} backup(s) disponível(is). Restaurar sempre usa o último backup íntegro ainda não restaurado.";
            }
        }
        catch (UnauthorizedAccessException)
        {
            RestoreButton.IsEnabled = true;
            ShowStatus("Os backups existem, mas esta conta não possui permissão de leitura. A restauração elevada ainda pode funcionar.", InfoBarSeverity.Warning);
        }
    }

    private void SetBusy(bool busy, string status)
    {
        BusyRing.IsActive = busy;
        ApplyButton.IsEnabled = !busy;
        RestoreButton.IsEnabled = !busy;
        OperationStatusText.Text = status;
    }

    private void ShowStatus(string message, InfoBarSeverity severity)
    {
        StatusInfoBar.Severity = severity;
        StatusInfoBar.Title = severity switch
        {
            InfoBarSeverity.Success => "Concluído",
            InfoBarSeverity.Warning => "Atenção",
            InfoBarSeverity.Error => "Erro",
            _ => "Estado"
        };
        StatusInfoBar.Message = message;
        StatusInfoBar.IsOpen = true;
    }
}
