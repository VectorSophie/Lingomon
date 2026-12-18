# Privacy Policy for Lingomon

**Last Updated:** December 18, 2026

## 1. Introduction
Lingomon ("we", "our", or "us") respects your privacy. This Privacy Policy explains what information the Lingomon Chrome Extension handles, where it is sent, and how you can control it.

Lingomon works without an account. Signing in with Google is optional and only needed for the online features (profile, Battle Arena against other players, friends, history and cloud backup).

## 2. Data Collection and Usage

### 2.1. Local Data Storage
Your gameplay data is stored on your device with Chrome's `chrome.storage.local` API:
*   **WordDex**: each word you catch, with its definition and rarity data, the time you caught it, the **website domain** you caught it on (for example `en.wikipedia.org`, not the full address), and a **short snippet of the surrounding page text** (up to 300 characters) to show how the word was used.
*   **Statistics**: achievements, streaks, badges, training (quiz) progress, and a list of the website domains where you caught words, with a word count and first/last catch time per domain.
*   **Settings**: language (English/Korean), dark mode and sort order.

If you sign in, the Supabase sign-in session (access and refresh tokens) is kept in the extension's own local storage so you stay signed in.

### 2.2. External API Usage
To look up a word you catch, Lingomon sends **that word** to these services. No page address, page text or account information is sent to them.
*   **Free Dictionary API** (api.dictionaryapi.dev): English definitions and etymology.
*   **Datamuse API** (api.datamuse.com): word frequency (rarity), related words for evolutions.
*   **MyMemory Translation API** (api.mymemory.translated.net): Korean mode only. Translates the word, and the English definition, example and etymology text returned by the dictionary.
*   **Korean Learners' Dictionary API** (krdict.korean.go.kr): Korean mode only. Korean definitions.
*   **Context7 API** (context7.com): checks whether a word is a technical/library term.
*   **PubChem (NIH)** (pubchem.ncbi.nlm.nih.gov): chemistry data.
*   **Solar System OpenData** (api.le-systeme-solaire.net): astronomy data.
*   **GBIF** (api.gbif.org) and **Paleobiology Database** (paleobiodb.org): biology taxonomy data.

Images are also loaded from:
*   **DiceBear API** (api.dicebear.com): robot avatars. The avatar is requested with your avatar seed, which is your account's user ID unless you have picked a different avatar.
*   **Ko-fi** (storage.ko-fi.com): the images of the "Support me on Ko-fi" button in the popup.

### 2.3. Sign-in and Online Features (optional)
Online features use **Supabase** (supabase.co) as the backend.

**Sign-in.** "Sign in" opens Google's sign-in page through Chrome's `identity` permission (`chrome.identity.launchWebAuthFlow`). Google shares your account's **email address, name and profile picture** with Lingomon's Supabase authentication service, which stores them with your account and assigns it a user ID. The extension itself only reads your email address to show "Logged in as …" when you hover over the profile button; it does not save it anywhere else.

**What is stored in Lingomon's Supabase database when you are signed in:**
*   **Profile**: user ID, username (initially "Trainer" plus the first characters of your user ID; you can change it), avatar seed, title, featured badge, total word count, rating, wins and losses.
*   **Automatic backup**: every time you open the Profile tab (and when you press "Backup Data"), a copy of your WordDex, achievements, streaks, badges and the list of domains where you caught words is saved to your account, where only you can read it (it is not part of your public profile). This includes the caught-on domain, page-text snippet and timestamps described in 2.1. If you sign in on a browser where your WordDex is empty, this backup is restored automatically.
*   **Battle team**: the words in your defense team and its power.
*   **Battle history**: for each battle (online or against a bot), the opponent's name and avatar (and user ID for online opponents), both teams, the result and the rating change.
*   **Friends**: friend requests and accepted friends.

Rating, wins and losses are updated by the server when a battle finishes.

**What other players can see.** Other players can find you by username (friend requests and friend battles). Matchmaking, battles, friend lists and battle history show them your username, avatar, rating and defense team.

### 2.4. What we do not do
*   We do not sell your data or use it for advertising.
*   We do not collect your full browsing history. Only the domain of the page where you deliberately catch a word, and a snippet of that page's text, are recorded.

## 3. Permissions
The extension requests the following permissions:
*   **Context Menus**: to let you right-click a selected word to "catch" it.
*   **Storage**: to save your game progress locally.
*   **Identity**: to run the optional Google sign-in flow.
*   **Content script on all sites**: to read the word you selected and its surrounding text when you catch it, and to show the catch animation. It remembers which element you last clicked so it can take that snippet, and reads or stores nothing from a page until you catch a word.
*   **Host Permissions**: to connect to the APIs listed above and to Supabase.

## 4. Data Security
All network requests use HTTPS. Local data stays on your device and is protected by your browser. Cloud data is stored by Supabase; access is limited by your sign-in session and database access rules.

## 5. Your Choices
*   You can use Lingomon without signing in; then nothing is stored in the cloud.
*   Uninstalling the extension deletes all local data.
*   To delete your account and cloud data (profile, backup, team, history and friends), open an issue on our [GitHub Repository](https://github.com/VectorSophie/Lingomon/issues) asking for deletion. We will not ask you to post personal details publicly.

## 6. Contact
If you have questions about this policy, please open an issue on our [GitHub Repository](https://github.com/VectorSophie/Lingomon/issues).
