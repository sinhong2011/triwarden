# Use API keys with a local tool

This feature is for development tools and AI agents.
You can use Triwarden for passwords without enabling it.

## Open the guide

1. Open **Settings > Developer**.
2. Turn on **Show Secrets**.
3. Unlock the account you want to use.
4. Open **Secrets** and select **Walk me through it**.

If you already have a provider key, select **I have an API key** on the empty Secrets page. Save it in your vault and tool setup opens with that key selected. You can also start with **Import from an .env file** or **Use a key already in the vault**.
You can reopen the guide from the question-mark button, **Secrets options > Setup Guide…**, or **Start Setup Guide…** in **Settings > Developer**.
The Help topic **Secrets** also opens it.
You can close the guide at any time. It remembers the page, not a key value or an approval.

### Try the approval first

On the **Key** step, select **Try a Practice Run**. Review the built-in tool and the sample key named `TRIWARDEN_TEST_KEY`, then choose **Allow Once** and confirm with Touch ID or your Mac password.

The tool checks the sample on your Mac. You don't need Python, a Terminal installation, or a provider account. Practice leaves your vault, saved tools, and permissions unchanged. You can deny the request and try again.

When you see **Practice complete**, choose **Set Up My Tool**. The guide offers your saved keys or opens a blank key form if you have none. If you've already chosen a key, you'll go straight to choosing a tool. You can return to the **Key** step to import an `.env` file instead. You'll review and approve your real tool separately.

## 1. Save a key

Choose the path that matches your current setup:

- **My project has an .env file** shows a masked preview of one file. Select the keys and confirm the destination account. The file is only read.
- **I have an API key** saves an existing provider key to your vault.
- **My key is already in the vault** selects an API key from an unlocked account.

The value and its variable name have different roles.
For example, `OPENAI_API_KEY` is the name an application reads. The hidden API-key field contains the value.
Triwarden supplies the selected value under the variable name in the saved tool setup.
It cannot infer every program's required variable name.

The vault stores an ordinary Secure Note with custom fields. Other Bitwarden clients can read the item.

## 2. Choose the tool

Select **Set Up Tool…**. Choose a recipe and enter a recognizable tool name.
Recipes cover Claude Code, Codex CLI, Gemini CLI, Cursor CLI, Aider, OpenCode, npm, pnpm and Bun projects, Node.js and Python scripts, Python scripts with uv, and any other program.
Confirm the installed program, project folder, and every variable name.
Review the exact command and selected keys before you save.
The key picker groups keys by account and server. Search by service, account, server or variable name. Use **Change Key…** to switch the primary key and keep your project settings, then review the updated setup before saving.
After you choose a key, the guide lists only saved tools that use that key from that account. For an `.env` import, the tool must use all the selected keys under the imported variable names. If several tools match, choose the project you want. If none match, select **Set Up Tool…** or open **Secrets** to change an existing setup.

To use one key with several programs, open the key in your vault, click **Provide to Tool…** and choose **Choose Multiple…** before picking a program. For example, you can select Claude Code and Aider for the same Anthropic key. Check the program, project folder and variable for each, then use **Save & Next**. **Skip Tool** leaves that program unconfigured.

After the last tool, the summary lists what you saved and what you skipped. Choose **Copy Launch** beside a saved tool and paste the command into Terminal. If the terminal helper needs setup, click **Terminal Helper Setup…** first. Choose **Set Up…** beside a skipped tool to finish it without repeating the other steps.

If you stop partway through, your saved tools stay in Secrets. To add another later, open the key and click **Provide to Another Tool…**.

Each tool needs its own approval. Wait for one launch request to finish before starting the next. Once launched, the tools can run together.

For a real tool, use the variable name that its provider requires.
The Claude Code recipe uses an Anthropic API key. API use can charge that account instead of a subscription.
Confirm the intended provider account before you start it.

## 3. Connect Terminal

Select **Install Terminal Helper…**.
Move Triwarden to Applications before installation.
Select **Copy & Open Terminal**. Triwarden copies the install command and opens Terminal.
Paste the command with Command-V, press Return, and enter your Mac password.
macOS needs your password to add `tw` to `/usr/local/bin`, so this step runs in Terminal.
The setup window detects the new link and shows **tw is installed**.
If the guide still shows the old state, select **Check Again**.

The helper must link to this signed app.
Triwarden does not change `.zshrc` or `.bashrc`.
If Terminal finds another `tw`, use `command -v tw` to check its path.

## 4. Approve the first launch

1. Select the saved tool in the guide.
2. Copy the command under **Run this in Terminal**. Paste it into Terminal and run it.
3. Keep Triwarden running. If a required account is locked, unlock it in the prompt. Choose **Open Triwarden** if you prefer the main window.
4. Review the approval request. Check the tool, project folder, and keys.
5. Keep **Once** for this first test. Select **Allow Once** and confirm with Touch ID or your Mac password if asked.
6. Check the program's output.

On a Mac with a notch, a verified launcher requesting one API key normally asks at the top of the screen.
Requests for a login password or another hidden field always use the full approval window. Check the field shown below the item name, even if the variable is called `API_KEY`.
Select **Details…** there to see the full approval window with the command and folder.
Change where prompts appear in **Settings → Developer → Access status → Unlock and approval prompts**.
If you used Touch ID or your Mac password in this request’s unlock prompt, **Allow Once** can skip a second check for one key from a verified launcher.
Press Escape to cancel. The 60-second limit includes unlocking, online refresh and approval.

Select **The tool started as expected** only after your tool starts successfully.
Copying a command or saving a setup does not confirm a successful launch.
The guide uses your confirmation for navigation. It does not verify the program or grant access.
Each launch refreshes the required vault accounts online. If sync fails, restore the connection before you try again.

If no card appears, check helper setup and keep Triwarden open.
If the request expires or an account locks during approval, run the saved command again.
If a key is missing, use **Edit Setup…** in Secrets to select it again.
If the provider rejects a real key, check the provider account and key.
Remove credentials from logs and screenshots before reporting a problem.

## 5. Use it again

Press **⇧⌘Space** to open the command palette. For a project in `storefront/api`, search for `storefront`, `api` or `Codex storefront`. To hide vault items from the results, start with `>`.

With multiple accounts, type `@alex` to filter by email. If several accounts match, select the email and server with **↑** or **↓** and press **Return**. Your search words stay in the field. Remove the account chip to search across accounts again.

Under **Saved tools**, check the project and key names. Use **↑** and **↓** to select a tool. Press **Return** to copy its launch command, then paste it into Terminal. Only the command goes on the clipboard. The usual approval rules apply when you run it.

If the tool needs attention, **Return** takes you to the relevant vault, helper setup or saved tool. Press **→** to inspect the setup in **Secrets** at any time.

You can also open **Secrets**, select the saved tool and copy its launch command there.
A ready tool also shows a short alias, such as `tw-documentation-assistant`.
If tools share a name, look for the project folder or tool ID in the suggested alias.
Select **Copy Alias**, add the copied line to `~/.zshrc`, and open a new terminal. Then type the alias name.
You can also run `tw run` to choose a saved tool, or `tw tools list` to list exact commands.

Once remains the default approval.
For repeated launches, you can select **10 minutes** or **Until lock**.
Temporary access applies to the same saved command and authenticated launcher process.
A new terminal or launcher can require approval again.

While a tool has temporary access, a small status at the top of the screen shows the time left.
Point at it or click it to **End** an approval or **Open Access**.
Open **Access > Permissions** to review or end temporary access. Tools with the same name show the project folder and, if needed, the tool ID so you can end the right approval.
**Allow Once** covers a single launch and leaves no active permission. **Access > History** lists SSH requests only. Triwarden does not record API-key launches there.
Lock, expiry, and revoke stop future delivery. They cannot recover keys that a program already received.
The receiving program can read, retain, or transmit keys. Other processes under your user account may inspect them.

For an `.env.triwarden` reference file, select **Save .env References…** in the guide or in the tool's menu in Secrets.
Triwarden does not add aliases to shell files.
Ordinary dotenv loaders cannot resolve Triwarden references. Use the exported file with `tw`.

If you imported a plaintext `.env`, the source still contains its original values.
After the tool works, delete each imported line with your editor and test again.
Delete the whole line, not just the value. An empty `KEY=` can override the key that Triwarden supplies.
Keep other settings that the project needs.

## Rotate a key on this Mac

1. Create a replacement with your provider while the old key still works. Open the old key in your vault and choose **Rotate Key…** under **Used by**.
2. Check the projects and variable names, including paused tools. Choose a saved replacement or use **Save a Key…** to save it as a separate vault item. **Cancel** leaves the tool settings unchanged and keeps any key you just saved.
3. Choose **Update Tools**. This changes every listed use on this Mac and ends temporary tool approvals. Both vault items remain. Running programs may still hold the old key.
4. If a project starts with `.env.triwarden`, select **I launch with .env.triwarden** beside its tool. Choose **Re-export…**, then **Save File…** and confirm the destination. The old file still points to the previous key and will fail the launch check.
5. Restart each tool with **Copy Launch** and approve its request. For a project using a reference file, run the command for the newly saved file. **Key delivered** means Triwarden sent the key to the launch helper. Try an operation that uses the provider, then select **Works with new key** if it succeeds. Paused tools stay paused until you choose **Resume Tool**.

To continue later, open either key and choose **Check Tools…**. Only the latest check is kept in memory. Locking the vault clears the check and keeps your saved settings. If the replacement fails, you can rotate back to the old key while it still works. Check the full list first, as the replacement might already be in use by other tools.

After locking the vault, you can still re-export a reference file from the tool’s menu in **Secrets** with **Save .env References…**.

Check other devices and services before revoking the old key with your provider. Triwarden cannot revoke it for you.

## Remove a key

Before moving a key to Trash, review the affected tools in the confirmation. This includes paused tools and tools that use that key alongside others. To keep using one, restore the key or open its setup and select a replacement. **Change Key…** replaces the primary key. For an additional key, remove it from the setup and add the replacement.

## Hide the developer interface

Turn off **Settings > Developer > Show Secrets**.
API Keys, Secrets, the setup guide, and related creation actions disappear from the main interface.
The vault retains the items as ordinary Secure Notes.
This preference hides controls. It does not delete tools or stop configured launches.
An open setup can finish normally. The page closes after its forms close, so a visibility change does not discard input.
Use Access to end temporary approvals, or pause a tool in Secrets before hiding the controls.
Active API-key approvals remain visible in Access so you can end them.

Existing tool users keep their navigation after upgrading until they choose to hide it.
New users start with these developer pages hidden.

For format limits and advanced commands, see the [Terminal guide](local-secrets-dx.md).
