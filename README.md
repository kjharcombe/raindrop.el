# raindrop.el

Browse and manage your [Raindrop.io](https://raindrop.io/) bookmarks from Emacs. Run `M-x raindrop-list` to see bookmarks across all your collections, or put point on a URL in any buffer and run `M-x raindrop-add` to save it.

## Installation

You need Emacs 28.1 or later with native JSON support, and curl 7.43 or later on Emacs’s `exec-path`.

### Doom Emacs

From the repository root, copy the package into your Doom configuration directory. For the usual `~/.config/doom` layout, run:

```sh
mkdir -p ~/.config/doom/lisp
cp raindrop.el ~/.config/doom/lisp/
```

If you use a custom Doom directory, evaluate `M-: doom-user-dir RET` to find it and use that path in the commands above.

Add this line to your Doom `config.el`:

```emacs-lisp
(load (expand-file-name "lisp/raindrop.el" doom-user-dir))
```

Save the file. To load the package in your current session, place point after the closing parenthesis and run `M-x eval-last-sexp`. Doom loads the file automatically on subsequent starts.

### Standard Emacs

Download [raindrop.el](raindrop.el), run `M-x package-install-file`, and select the downloaded file. This installs the package and makes `raindrop-list` and `raindrop-add` available through `M-x`.

## Connect your Raindrop account

1. Open [Raindrop’s integration settings](https://app.raindrop.io/settings/integrations). Create an app for your personal account, open its settings, and copy the **Test token**.
2. If you use GnuPG with Emacs, open `~/.authinfo.gpg` in Emacs. Add the following entry, replace `YOUR_TOKEN` with the token, and save the encrypted file:

   ```text
   machine api.raindrop.io login raindrop password YOUR_TOKEN
   ```

   You can also use another Emacs `auth-source` backend. Use `api.raindrop.io` as the host, `raindrop` as the login, and the token as the password.
3. Run `M-x raindrop-list`. When loading finishes, the mode line shows the bookmark count. An empty account shows `[0]`.

The package retrieves the token through `auth-source` and sends it to curl over standard input. Requests go to the Raindrop API over HTTPS. [Raindrop authentication guide](https://developer.raindrop.io/v1/authentication/token)

## Using the bookmark list

The `*Raindrop*` buffer shows **Title**, **Tags**, and **URL**. It fetches every page in the background and displays the complete list, newest first, excluding Trash. Click a column heading to sort, or run `M-x isearch-forward` to find a title, tag, or URL.

| Key | Action |
| --- | --- |
| `RET` | Open the bookmark at point using your configured browser. |
| `a` | Add an HTTP or HTTPS URL. The title and comma-separated tags are optional. |
| `e` | Edit the title and tags of the bookmark at point. |
| `d` | Confirm and move the selected bookmark to Raindrop Trash. |
| `g` | Refresh the list from Raindrop. |
| `q` | Quit the bookmark view. |

New bookmarks go to **Unsorted** by default. To save one to a different collection, run `C-u M-x raindrop-add` and enter its numeric collection ID when prompted. You can find the ID in the collection’s URL in the Raindrop web app.

## Configuration

Run `M-x customize-group RET raindrop RET`, or set these variables in your Emacs configuration.

| Variable | Default | Meaning |
| --- | --- | --- |
| `raindrop-default-collection` | `-1` | Destination for new bookmarks. Use `-1` for Unsorted or a positive collection ID. |
| `raindrop-page-size` | `50` | Bookmarks per API request, from 1 to 50. The list fetches subsequent pages automatically. |
| `raindrop-request-timeout` | `30` | Maximum seconds for each API request. Use a positive integer. |

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Emacs asks you to set the auth-source password | Check the host and login against the example above. If you use an encrypted file, confirm Emacs can open it. |
| HTTP 401 after replacing a token | Verify the new token, run `M-x auth-source-forget-all-cached`, then refresh the list. |
| HTTP 429 | Wait before refreshing. A page size of 50 uses the fewest requests for a full list. |
| A connection fails while saving or deleting | Press `g` and check the bookmark’s state before repeating the operation. |
| Emacs reports “Install curl first” | Evaluate `M-: (executable-find "curl") RET`. A result of `nil` means Emacs cannot find curl on its executable path. |

## License

GNU General Public License, version 3 or later (`GPL-3.0-or-later`). [License text](https://www.gnu.org/licenses/gpl-3.0.html)
