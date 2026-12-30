using Avalonia.Controls;
using OmniRCM.Rcm;

namespace OmniRCM;

public partial class AddPayloadSourceDialog : Window
{
    private static readonly string[] ReservedNames = ["fusee", "hekate", "tegraexplorer", "custom"];

    public AddPayloadSourceDialog()
    {
        InitializeComponent();

        IsZipCheck.IsCheckedChanged += (_, _) => ZipPatternPanel.IsVisible = IsZipCheck.IsChecked == true;
        ConfirmButton.Click += (_, _) => Confirm();
        CancelButton.Click  += (_, _) => Close(null);
    }

    private void Confirm()
    {
        string name       = NameBox.Text?.Trim() ?? "";
        string repo       = RepoBox.Text?.Trim() ?? "";
        string assetMatch = AssetMatchBox.Text?.Trim() ?? "";
        string forge      = (ForgeBox.SelectedItem as ComboBoxItem)?.Tag as string ?? GitForge.Auto;

        if (name.Length == 0 || repo.Length == 0 || assetMatch.Length == 0)
        {
            ShowError("All fields are required.");
            return;
        }

        if (!GitForge.TryParse(repo, forge, out _, out string repoError))
        {
            ShowError(repoError);
            return;
        }

        if (ReservedNames.Contains(name.ToLowerInvariant()))
        {
            ShowError("That name is reserved, please choose another.");
            return;
        }

        var source = new CustomPayloadSource
        {
            Name            = name,
            Repo            = repo,
            Forge           = forge,
            AssetMatch      = assetMatch,
            IsZip           = IsZipCheck.IsChecked == true,
            ZipInnerPattern = ZipPatternBox.Text?.Trim() is { Length: > 0 } p ? p : "*.bin",
        };

        Close(source);
    }

    private void ShowError(string message)
    {
        ErrorText.Text      = message;
        ErrorText.IsVisible = true;
    }

    public static async Task<CustomPayloadSource?> AskAsync(Window owner)
    {
        var dialog = new AddPayloadSourceDialog();
        return await dialog.ShowDialog<CustomPayloadSource?>(owner);
    }
}