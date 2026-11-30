# Handover

Take over a role, one step at a time. **Handover** is a free Mac app that turns one file into a guided first month, a daily list of what's due and a reference you can search. The file is an open format that you can write with any AI chat. Two or three people can work on the same handover through a shared iCloud Drive, Google Drive or Dropbox folder.

**[Download for Mac](https://github.com/incrhst/handover/releases/latest/download/Handover.dmg)** · [Website](https://incrhst.github.io/handover/) · [The format](spec/SPEC.md)

## How the pieces fit together

```mermaid
flowchart TB
  chat["AI chat + the interview prompt<br/>Claude, ChatGPT or Gemini"] --> file
  skill["Agent skill<br/>create, check, convert, merge"] --> file
  file(["role.handover"]) -- "opened in the app" --> folder

  folder[("Data folder<br/>handovers/ · progress/<br/>daily/ · backups/")]

  folder <--> mcp["MCP server<br/>Claude Desktop or Claude Code"]
  folder <--> app["Mac app<br/>Swift window around a web page"]
  folder <-- "cloud service" --> other["The other people's Macs"]

  app --> out["Notifications · Apple Reminders · a calendar file<br/>reports, exports and the transition kit"]
```

- **Writing the file.** Any AI chat writes a handover with [the interview prompt](site/prompt.md). The [agent skill](skills/handover/SKILL.md) does the same in Claude Code and other agents, and can also check, convert and merge files.
- **One folder holds everything.** The app keeps the handovers, each person's ticks, the morning sheets and the backups in one data folder, `~/Documents/Handover` unless you choose another. Put it in iCloud Drive, Google Drive or Dropbox to [work on a handover together](#working-on-a-handover-together).
- **Three things read and write it.** The Mac app, the [MCP server](#use-it-with-claude-mcp) and the other people's Macs. Changes made at the same time are merged item by item, whoever makes them. The MCP server reads your ticks but never ticks anything off.
- **One copy of the logic.** The app, the skill's command-line tool and the MCP server all use the same `core.js`, so they agree on validation, schedules and merging.
- **What the app sends out.** Reminders as Mac notifications, the regular jobs in Apple Reminders (ticks sync both ways), a calendar file, and reports, exports and the transition kit for people who don't use the app.

## How it works

1. Download `Handover.dmg` and drag Handover to Applications.
2. Copy [the AI prompt](site/prompt.md) into Claude, ChatGPT or Gemini. It interviews the outgoing person, one question at a time, then writes the handover file.
3. Save the answer as `role.handover` and open it in Handover.
4. Follow the first-month path, tick off today's duties and search when you need an answer.
   The sidebar lists every part of the handover with a count: **Overview** shows them all as tiles, then **Do** (Today, First weeks, Regular jobs), **Look up** (Guides, People, Who decides, When this happens, Systems and access, About the role, Reference) and **Track** (Open items, Handover plan). Search is always at the top, and the handover's name sits at the top of the sidebar with **Switch** and **Close** beside it. The transition kit has the same layout.
   A job that takes time to do has a lead time: a vehicle's registration and fitness might need 90 days, its insurance 30. It shows under **Start now** that many days before its date, with the days left, and stays there until you tick it; **Next 7 days** and **Coming up** show the day it starts.
   A task or job can carry its guides: the step-by-step guide, SOP, template or recording for doing it, from the **Documents** list, or a section of the reference. They show as buttons on the task, and one click opens the guide in a panel over the list, with its link, where it's kept and whether the access check passed, so you never lose your place. Choose them with **Edit…** on the task or job (format 1.4).
   A handover can keep a **staff roster** (format 1.5): who works which days at a house, villa or office. Add one from the Overview. Each role has its regular staff and its relief options in order, first choice first, and a relief option can be relief staff or someone from another role. The roster flags what needs deciding in the next 8 weeks, with a button for the fix: someone who avoids public holidays rostered on one (double time), a role left short because someone is off, a guest stay below a role's minimum. Click a day in the week to take someone off or put someone on, and copy the week for WhatsApp. The roster is saved in the handover file, so it moves to another Mac with the data folder and is shared, change by change, through a shared folder.
   Reminders come as Mac notifications, even with the window closed or Handover quit. Each morning, at the time the daily sheet is written (7:00 unless the file sets another), one says what's to do that day: jobs due, overdue and under way, and work in progress that is due. A job with a time gets its own reminder at that time: click **Done** to tick it off, or put it off: **Remind Me in an Hour**, **This Afternoon** or **Tomorrow**. Turn either kind off in **Settings**. The first time there is something to remind you of, macOS asks whether Handover may send notifications. They stay on screen until you deal with them, unless you choose Banners for Handover in System Settings › Notifications. **Settings › Send a test reminder** shows one straight away, to see how they look and try their buttons.
   Handover keeps reminding you until things are done. **Settings › Keep reminding me until it's done** sets how hard it pushes, within your working day (9:00 to 17:30, Monday to Friday, in the handover's time zone, unless you change the hours or tick other working days, weekends included):
   - **Gentle**: the morning summary and timed jobs only.
   - **Firm** (the default): also at 11:00 and 15:00 while anything due is still open, naming what is overdue and for how long, and a note once a day when nothing has been ticked for 3 days, with what is waiting and the first-weeks tasks left. Work with a lead time joins in its last 3 days.
   - **Relentless**: every two hours, work with a lead time all the way, and the note after 2 days.

   A reminder about one job has **Done** too. The Dock icon shows how many things need doing today.
   To keep reminding you after you quit Handover or restart your Mac, a small background task runs every 15 minutes: it reads the open handover and your ticks from the data folder, works out the reminders with the same code as the app, brings them up to date and stops. It shows in **System Settings › General › Login Items**; turn it off with **Settings › Keep reminding me while Handover is quit**.
   To see the jobs in your own calendar, use **Share & export › Add jobs to calendar (.ics)…**, or **Calendar** next to a job under **Regular jobs** for just that one. It saves a calendar file that Apple Calendar, Google Calendar and Outlook can import: each job is one event that repeats on its schedule, at its time in the handover's time zone or all day when it has no time, with an alert its lead time before. Ticks stay in the app, and the calendar doesn't change when the jobs do: save the file again after an edit (each job keeps the same ID, so many calendars update it rather than add a copy).
   To tick jobs off on your iPhone, turn on **Settings › Keep my jobs in Apple Reminders**. Each regular job shows in a Reminders list named after the handover, a week before it's due (or from the day its work has to start), with its date, time and details. Tick it in Reminders, on your iPhone or in the app: a tick in one place shows in the other, and once a job is ticked its next date appears. Changing a job in the app changes its reminder; changes you make to a reminder in Reminders are left alone. Only the handover that is open is kept up to date, and each person on a shared handover has their own list. The first time, macOS asks whether Handover may use Reminders.
   Anything the AI couldn't fill in shows as a gap. Click **N gaps to fill**, or any gap on the page, and type what's missing. The app saves it to the file and refuses passwords, PINs, codes and card or bank numbers.
   Work through **Needs attention** and the records: **Resolve…** marks an item fixed, done, handed to the principal or no longer needed, and **Reopen** undoes it. **Add…** records something new as you find it: a thing in progress, a gap, a rule, a decision, a risk, a system and who grants access to it, a document or a who-decides card (format 1.1 files). **Edit…** corrects anything that isn't accurate: a record, a task in the first weeks, or a job, including how often it happens, its area of work and its lead time (**Regular jobs** lists every job, including the ones done as needed, where you can also add and delete them). The item keeps its place and its ticks, and the change goes in the change log. **About the role** holds what a job description is made from: the purpose, location, hours, travel, skills and what good looks like; **Edit…** there changes it. **Edit dates…** on the handover panel changes when preparation starts, the outgoing assistant's last day, the incoming assistant's first day and the track. Leave the first day empty while nobody is hired or the date isn't known: the handover then runs with no overlap until it is set.
   **Report for …** makes a short, plain report for the principal at any point: *What we're working on*, *The assistant's jobs*, *What needs you* or a *Job description*. Each opens with a summary worked out from the file, never claiming more than it shows, and leaves out anything the principal may not see. The job description groups the jobs by area of work and adds the authority and limits, working relationships, systems, and the skills and measures in the file; it leaves out anything marked for some people only, and every contact. Tick more than one to put them in one document: a short overview, then each report as its own part with its figures and summary, under a title that says where the handover is, such as *Handover update: 24 days to Priya's last day* or *Handover update: Marcus's week 8* (or one you type). Its cover counts the days to the outgoing assistant's last day, or the days since, next to the handover date. Preview it, then save it as PDF, Word, Excel or Markdown to send. In Excel, an Overview sheet with the summary (for a job description, the purpose of the role) comes first, then a sheet for each part, with filters and a Heading column for sub-headings such as *Decides alone*. Every report and exported document ends with a short note that it was made with Handover, a free Mac app by [Incrementic](https://incrementic.com), with links to the website and the download.
5. Share the file with the next person (**Share & export › Share handover file**), or export it with your progress to move it to another Mac or tool. After saving it, the app gives you a one-line note to send with it, saying how to open it on a Mac and where to get the app. Copy it, or use **Share…** to send the file and the note by Mail, Messages or AirDrop. To work on it together, share the data folder instead (see [Working on a handover together](#working-on-a-handover-together)).
6. For someone who won't use the app, such as the principal, use **Share & export › Export items as a document…**, or the **Export…** button on any panel: pick the parts to share (the overview, who's who, jobs, tasks, records, reference sections, the handover plan, sign-off and more, down to single items) and save them as PDF, Word or Excel.
7. To hand over without the app, use **Share & export › Transition kit (HTML)…**. It saves the whole handover as one `.html` file that opens in any browser, offline, with nothing to install: the first weeks with ticks, Today and the regular jobs, the records, who decides what, people, questions, the reference and search. It's a read-only copy: ticks and notes stay in that browser, and **Export with my progress** inside the kit carries them into the app later. Choose the **Newcomer copy** (the default: the knowledge only, nothing marked for some people only, no process state or closed items) or the **Full record** for the people running the handover. The kit holds only what the file holds, never a password or key, and makes no requests to the internet.

The app keeps its files in `~/Documents/Handover` (you can choose another folder, such as one in iCloud Drive, Google Drive or Dropbox):

| Folder | What's in it |
|---|---|
| `handovers/` | Each handover you've opened |
| `progress/` | Ticks, notes and start date, per handover and per person (`<handover>.<your Mac account name>.json`) |
| `daily/` | The task sheet, written each morning at 07:00 while the app is running |
| `backups/` | A dated copy of the two folders above, every day, last 30 days. `backups/conflicts/` keeps any extra copy a cloud folder made, once it has been merged in |

**Handover › Settings…** (⌘,) opens Settings from anywhere, even with no handover open. Turn on **Settings › Open at login** so the morning sheet is always written.

### Working on a handover together

You share the whole data folder, the **Handover** folder that holds `handovers/`, `progress/`, `daily/` and `backups/`. Don't share only `handovers/`: the app looks for all four inside the folder you choose, and `progress/` is where each person's ticks are kept. The default `~/Documents/Handover` is only on your Mac (unless iCloud syncs your Documents folder), so move it to a cloud service first:

1. In **Settings › Change folder…**, choose or create a folder in iCloud Drive, Google Drive or Dropbox, such as `iCloud Drive/Handover`. The app asks which handovers to bring, then copies those (with their progress and morning sheets) into it and uses it from then on. Your old folder keeps everything, and the app no longer uses it.
2. Share that folder with the other people (for example the incoming assistant, and whoever is running the handover) from Finder or the cloud service.
3. Each of them chooses the same folder in **Settings › Change folder…** on their Mac.

No server and no account is involved: the cloud service copies the files, and the app does the rest.

- **Changes show up on the other Macs** a few seconds after the cloud service copies the file across.
- **Changes made at the same time are combined.** A save never overwrites anyone else's work: if the file changed since the app last read it, the app merges the two, item by item. If someone else changed the same field of the same item as you, your version is kept and the app tells you which field.
- **Extra copies are folded in.** When a cloud service keeps two versions side by side (iCloud's conflict versions, or a file such as `role (Priya's conflicted copy).handover`), the app merges the extra one in and moves it to `backups/conflicts/`. Here the app can't tell which side changed a field, so where the copies differ the one on your Mac wins.
- **Everyone keeps their own ticks and notes.** Progress is saved per person, and once two or more people share a handover, each person's morning sheet gets their name too.
- **Everyone with the folder sees everything in it**, including items marked for some roles only. Share the folder only with people who may see the whole record. For the principal, use the reports and exports.
- **One folder per Mac, shared as a whole.** Every handover in the folder goes to everyone who can open it, so you can't share one handover with one person and another with someone else from the same folder. Keep a folder for each group of people, and switch between them with **Change folder…**: it only brings the handovers you tick, and none start ticked when the folder already has someone's handovers in it. For someone who should see just one handover, send the file from **Share & export** instead. That's a copy, so their changes won't come back to you.

**OneDrive hasn't been tested yet.** It should work, because the app only needs a folder that a cloud service keeps in step, but nobody has tried it. This is our best guess at how it would go:

- **Setting it up.** One person shares the folder in OneDrive and the other chooses **Add shortcut to My files**, so it syncs to their Mac under `~/Library/CloudStorage/OneDrive-…`. Both then choose that folder in **Settings › Change folder…**.
- **Changes and merging** should work as they do with Google Drive and Dropbox. The app watches the file for changes and merges before it saves, whichever service copies it. A file OneDrive hasn't downloaded yet is fetched when the app reads it.
- **Extra copies are the part to watch.** OneDrive doesn't use iCloud's conflict versions, so the app can only find an extra copy by its name. We think OneDrive names one after the computer that saved it, such as `role-Priyas-MacBook-Pro.handover`, and the app should fold that in. If a computer's name is all lowercase letters, digits and hyphens, the copy could instead show up as a second handover in the list.

If you try it, [tell us how it went](https://github.com/incrhst/handover/issues). To check it, make a change to the same handover on both Macs while one is offline, reconnect it, and see whether the app merges the extra copy and moves it to `backups/conflicts/`.

The app checks GitHub for a new release once a day (or **Handover › Check for Updates…**). Installing one downloads the DMG, checks its SHA-256 and confirms the new app is signed by the same Apple developer team before swapping it in and relaunching. The only network request the app makes is this check, and you can turn it off in Settings.

## The format

A `.handover` file is UTF-8 JSON: a `path` of stages and tasks, `recurring` duties on a schedule, `questions` with short answers and reference `sections`. Version 1.4 lets a task or job name its guides: the documents (a step-by-step guide, a recording, a template) to open with it, and on a first-weeks task a section of the reference. Version 1.3 adds a lead time on regular jobs: how many days before its date the work has to start, so a renewal or a filing goes on the list in time. Version 1.2 adds the role itself (purpose, location, hours, skills and what good looks like), an area of work on each job and the jobs done as needed, so a file can produce a job description. Version 1.1 adds the full record of an assistant handover: people and stakeholders, the plan and the questions for the principal, gaps, rules, decisions, risks, systems and documents, who decides what (with limits and approvers), the final check, sign-off and check-ins. Every 1.0 file is still a valid 1.1 file.

See [the specification](spec/SPEC.md), the [JSON Schema](site/schema/v1.json) (frozen copies: [1.0](site/schema/v1.0.json), [1.1](site/schema/v1.1.json), [1.2](site/schema/v1.2.json), [1.3](site/schema/v1.3.json), [1.4](site/schema/v1.4.json)) and two examples: [an executive assistant handover with no overlap](site/examples/ea-no-overlap.handover) (1.2, the reference case) and [a simpler operations lead handover](site/examples/sample.handover) (1.0). Other tools are welcome to read and write it. `x-` fields are reserved for extensions.

Never put passwords or keys in a handover file. Say where they're kept instead.

## For AI agents

The [handover skill](skills/handover/SKILL.md) teaches Claude Code and other agents to create, convert, check, update and merge handover files:

```bash
npx skills add incrhst/handover
```

It includes a validator and schedule preview: `node scripts/handover.cjs check role.handover`, `… gaps`, `… due`, `… strip [--profile newcomer|record]`, `… render`, `… export` (items as PDF, Word or Excel), `… report` (a job description or a report for the principal, as PDF, Word, Excel, Markdown or HTML; `--kind working,jobs,needs` combines several), `… kit` (the whole handover as one HTML file that opens in any browser), `… ics` (the regular jobs as a calendar file), `… merge`.

### Use it with Claude (MCP)

Handover comes with an MCP server, so Claude can work with the handovers in your data folder. You can ask what's due today, ask where something is written down, or have it fill the gaps as you talk it through.

- **Claude Desktop:** download **[Handover.mcpb](https://github.com/incrhst/handover/releases/latest/download/Handover.mcpb)** and double-click it, or drag it onto **Settings › Extensions**. Leave **Data folder** empty to use the folder chosen in the app. The Mac app also offers this from its sidebar when Claude Desktop is installed, and again when a new version comes out.
- **Claude Code**, or any other MCP client that runs a command: after `npx skills add incrhst/handover`, add the server from the folder the skill went into. For the default install into the project, that is:

  ```bash
  claude mcp add handover -- node "$PWD/.agents/skills/handover/scripts/mcp-server.cjs"
  ```

  It needs only Node 16 or later. From a clone of this repository, use `skills/handover/scripts/mcp-server.cjs` instead.

| Tool | What it does |
|---|---|
| `list_handovers` | The handovers in the data folder, with their gaps and open records |
| `get_today` | What's overdue, what to start now, what's due today and in the next days, and the open first-weeks tasks, using your ticks from the app |
| `get_handover` | An overview, or chosen parts of the file |
| `search` | Where something is written: the reference, answers, tasks, jobs and records |
| `list_gaps` / `fill_gap` | What the handover still doesn't say, and filling it in |
| `add_record`, `edit_item`, `close_item`, `reopen_item` | The same changes as **Add…**, **Edit…**, **Resolve…** and **Reopen** in the app |
| `get_roster`, `change_roster` | Read the staff roster, with what needs deciding and the fixes to offer, and change it: people, roles and relief, holidays, guest stays, days off and cover |
| `make_report` | A report for the principal or a job description, as Markdown, or saved as PDF, Word, Excel or HTML |

It runs on your Mac and makes no network requests. Claude's changes go into the handover file the way a second person's would on a shared folder: the open app picks them up within a few seconds, and merges them if you were changing something at the same time. Each change is in the change log as made by an AI assistant, and the records Claude adds or edits show as **AI draft** until you edit them yourself. Like the app, it refuses passwords, PINs, codes and card or bank numbers. Ticking jobs and tasks off stays with you, in the app.

It finds the data folder the way the app does: `$HANDOVER_DATA`, then the folder chosen in **Settings**, then `~/Documents/Handover`. With more than one handover, Claude names the one it means, or uses the one last open in the app.

## Repository

| Path | What |
|---|---|
| `spec/SPEC.md` | The format specification |
| `site/` | The website, schema, example and AI prompt (published to GitHub Pages) |
| `app/web/` | The dashboard page (`index.html`) and the shared format logic (`core.js`) |
| `app/macos/` | The Mac app: a native window around the page, plus files, scheduling, backups and shared-folder sync |
| `skills/handover/` | The agent skill, and the MCP server (`scripts/mcp-server.cjs`). Run `scripts/sync-shared.sh` after changing `core.js`, the spec, schema, examples or prompt |
| `app/mcp/` | The Claude Desktop extension's manifest. `scripts/build-mcpb.sh` packs it with the server into `dist/Handover.mcpb` |
| `test/` | Format, merge and MCP server tests: `node --test test/*.test.cjs` |
| `scripts/` | Icon, build, notarisation and DMG scripts, and `capture.html`, which stages the website's screenshots of working together |

### Build it yourself

Needs Xcode or the Command Line Tools (Swift 5.9 or later). No other dependencies.

```bash
scripts/build-app.sh            # build/Handover.app, signed ad hoc
scripts/build-dmg.sh            # dist/Handover.dmg
scripts/build-mcpb.sh           # dist/Handover.mcpb, the Claude Desktop extension (needs Node)
```

To try the page in a browser without the app, serve the repo and open `app/web/index.html?src=../../site/examples/ea-no-overlap.handover`.

### Releasing

Releases are Developer ID-signed and notarised, so they open with no warning. The release's `Handover.dmg` is what the website's download button points to, and the app's updater checks it against `Handover.dmg.sha256` (it skips that check if the file is missing), so always attach both. To check a download by hand, put the two files in one folder and run `shasum -a 256 -c Handover.dmg.sha256`.

**From a Mac** (how releases are made today). Save the notarisation credentials once:

```bash
xcrun notarytool store-credentials handover --apple-id you@example.com --team-id TEAMID
```

Then tag `main`, build, and publish both files with release notes:

```bash
git tag -a v0.15.0 -m "Handover 0.15.0" && git push origin v0.15.0
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=handover scripts/build-app.sh 0.15.0
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=handover scripts/build-dmg.sh
scripts/build-mcpb.sh 0.15.0
gh release create v0.15.0 dist/Handover.dmg dist/Handover.dmg.sha256 dist/Handover.mcpb dist/Handover.mcpb.sha256 --verify-tag --title "Handover 0.15.0" --notes-file notes.md
```

If `security find-identity -v -p codesigning` lists more than one certificate with the same name, `codesign` refuses the name as ambiguous: set `SIGN_IDENTITY` to the certificate's SHA-1 hash from that list instead. Notarising the app and the DMG takes a few minutes.

**From GitHub Actions.** Add the secrets listed at the top of [`.github/workflows/release.yml`](.github/workflows/release.yml), then push a tag. Without those secrets the workflow skips itself, so a release published from a Mac is never overwritten.

## Licence

MIT. See [LICENSE](LICENSE).
