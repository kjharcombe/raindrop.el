# raindrop.el

Save the URL at point, search your [Raindrop.io](https://raindrop.io/) account and organise bookmarks without leaving Emacs.

**Version 1.1.0** adds server-side search, collection paths, tag completion, moving bookmarks and favourites. After a change, Emacs updates the affected row from the API reply. You can keep working through a long list without downloading it again after every edit.

## Installation

You need Emacs 28.1 or later with native JSON support and curl 7.43 or later on Emacs’s `exec-path`. The package uses built-in Emacs libraries. Only [raindrop.el](raindrop.el) is needed at runtime.

### Doom Emacs

From the repository root or the extracted release directory, run these commands for the usual `~/.config/doom` layout.

```sh
mkdir -p ~/.config/doom/lisp
cp raindrop.el ~/.config/doom/lisp/
```

If you use a custom configuration directory, evaluate `M-: doom-user-dir RET` to find it and use that path above.

Add the following to your Doom `config.el`. The Evil setting gives the bookmark buffer its own single-key commands.

```emacs-lisp
(load (expand-file-name "lisp/raindrop.el" doom-user-dir))

(with-eval-after-load 'evil
  (evil-set-initial-state 'raindrop-mode 'emacs))
```

For a first installation, select the block and run `M-x eval-region`. If upgrading from 1.0.0, replace the old copy and restart Emacs, including the daemon if you use `emacsclient`. This loads the new keymap. Your existing authentication entry and default collection ID still work.

### Standard Emacs

Download the source file [raindrop.el](raindrop.el). Run `M-x package-install-file` and select the downloaded file. The four commands below load the package on demand.

## Connect your Raindrop account

1. Create a personal app in [Raindrop’s integration settings](https://app.raindrop.io/settings/integrations), open its settings and copy the **Test token**.
2. If you use GnuPG with Emacs, open `~/.authinfo.gpg` in Emacs. Replace `YOUR_TOKEN` in the following entry and save the file encrypted.

   ```text
   machine api.raindrop.io login raindrop password YOUR_TOKEN
   ```

   You can also use another `auth-source` backend. Set the host to `api.raindrop.io`, the login to `raindrop` and the password to the token.
3. Run `M-x raindrop-list`. The mode line shows the number of bookmarks after loading. An empty account shows `[0]`.

Emacs passes the token to curl through standard input and makes requests over HTTPS. Keep the token out of your Emacs configuration and Git repository. [Raindrop authentication guide](https://developer.raindrop.io/v1/authentication/token)

## Commands

| Command | What it does |
| --- | --- |
| `M-x raindrop-list` | Show all active bookmarks, newest first, and clear filters. |
| `M-x raindrop-search` | Search the selected collection from the list, or search all bookmarks from another buffer. |
| `M-x raindrop-collection` | Choose a collection by path or ID, then display its direct bookmarks. |
| `M-x raindrop-add` | Save an HTTP or HTTPS URL. Emacs offers the URL at point. Use a prefix argument to choose a destination. |

### Find and file a bookmark

1. Run `M-x raindrop-collection` and choose **Unsorted**.
2. Press `/` and enter a phrase or a tag such as `#typography`. Raindrop runs the search on the server. See the [search operators](https://help.raindrop.io/using-search#operators).
3. Move to a result and press `f` to mark it as a favourite. The first column shows `*`.
4. Press `M` (uppercase M) and choose a destination. A path such as `Research / Printing [12345]` shows both the parent and the collection ID. The row leaves the Unsorted view when Raindrop confirms the move.
5. Press `A` to return to all bookmarks.

### Keys in the bookmark list

| Key | Action |
| --- | --- |
| `RET` | Open the selected URL using `browse-url`. |
| `/` | Search the current scope. Clear the prompt and press `RET` to remove the search. |
| `c` | Choose a collection and clear the search. |
| `A` | Clear both filters and show all active bookmarks. |
| `a` | Save to the configured default collection. |
| `C-u a` | Choose a destination by name or numeric ID when adding. |
| `e` | Edit the title and comma-separated tags. Use `TAB` to complete existing tags, or type a new one. |
| `M` | Move the bookmark to another collection. |
| `f` | Toggle favourite status. |
| `d` | Confirm and move the bookmark to Raindrop Trash. |
| `g` | Refresh using the current collection and search. |
| `q` | Quit the bookmark view. |

Click a column heading to sort. Use `M-x isearch-forward` to find text in the displayed rows. Collections with the same name have distinct ID suffixes. Choosing a parent collection shows its own bookmarks. Choose a child path to browse that subcollection.

### Refresh behaviour

List and search requests run in the background. Emacs keeps the previous view visible until all pages arrive. The collection and tag prompts fetch suggestions when opened. Press `C-g` to cancel while waiting.

After a successful write, the list updates locally. Only Raindrop can determine whether a changed bookmark matches every search operator. When the mode line shows **g to recheck**, press `g` to rerun that search. Use `g` to pick up changes made in other clients too.

## Configuration

Run `M-x customize-group RET raindrop RET` after loading the package, or set the following variables in your Emacs configuration.

| Variable | Default | Meaning |
| --- | --- | --- |
| `raindrop-default-collection` | `-1` | Destination for new bookmarks. Use `-1` for Unsorted or a positive collection ID from the collection picker. |
| `raindrop-page-size` | `50` | Bookmarks per API request, from 1 to 50. |
| `raindrop-request-timeout` | `30` | Maximum seconds per API request. Use a positive integer. |

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Missing auth-source password | Check the host and login against the example above. Confirm Emacs can open the encrypted file. |
| HTTP 401 after replacing the token | Verify the new token, run `M-x auth-source-forget-all-cached` and refresh. |
| HTTP 429 | Wait before refreshing. A page size of 50 uses the fewest requests for a full list. |
| Names or tag suggestions are unavailable | Enter a collection ID or type tags manually. Check `*Messages*` for the API error. |
| A connection fails during a change | Refresh and check the bookmark’s state before repeating the operation. |
| Emacs reports “Install curl first” | Evaluate `M-: (executable-find "curl") RET`. A result of `nil` means Emacs cannot find curl on its executable path. |
| A key runs an Evil command | Apply the Doom setting above, close the existing `*Raindrop*` buffer with `M-x kill-buffer` and reopen it. |

## Development

Run the offline ERT tests from the repository root. The tests use simulated API replies and require no account.

```sh
emacs -Q --batch -L . -l raindrop-test.el -f ert-run-tests-batch-and-exit
```

The implementation uses the [Raindrop REST API](https://developer.raindrop.io/v1). The tests cover pagination, collection paths, search encoding, confirmed writes, concurrent refreshes and error handling.

## Licence

GNU General Public License, version 3 or later (`GPL-3.0-or-later`). [Licence text](https://www.gnu.org/licenses/gpl-3.0.html)
