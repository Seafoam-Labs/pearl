# Users page mockups

Proposed **Users** page for the standalone Pearl Settings application, using the
implemented Settings window's rounded cards, lavender selection and responsive
rows. The [implementation plan](../../USER_ACCOUNTS_IMPLEMENTATION_PLAN.md)
maps these designs to the AccountsService/polkit boundary, the frontend-local
service pattern and the acceptance criteria.

| Preview | Review focus |
| --- | --- |
| [Users page, administrator](desktop.png) | Current-user card, own profile rows, other-users list, Add user action, System-group navigation with the new route. |
| [Add user dialog](dialogs.png) | Name/username validation surface, account type, password now vs at next login. |
| [Authorization preview](locked.png) | Standard role: admin actions carry a lock affordance; the illustrative authentication dialog stands in for the session polkit agent's conversation. |
| [Light appearance](light.png) | Light tokens, chips and destructive-action contrast. |
| [Narrow window](narrow.png) | 560-pixel viewport: Sections navigation, stacked rows, full-width fields. |

![Users page proposal](desktop.png)

## Review

Open [index.html](index.html) in a browser. It is a self-contained HTML/CSS/JS
prototype with inline vector icons, no remote resources and no service access.

- The sidebar's **Users** row (System group, marked *New*) is the designed page;
  other rows show an explicit placeholder.
- **Role** switches Administrator/Standard. Standard keeps own-profile editing
  and shows lock affordances on admin actions; triggering one opens the
  illustrative authentication dialog. Authenticating grants the preview admin
  role and continues the pending action.
- **State** switches Normal / Service unavailable / Pearl offline. Offline
  disables the own-password row with an explanation; unavailable shows the
  honest empty state with Retry.
- Dialogs: Change… (avatar picker with color options and image selection),
  Change… (own password), other-user rows (type, disable, reset, remove),
  Add user…, and the remove confirmation with keep/delete files. Guard rails
  are demonstrated: the last administrator cannot be demoted, disabled or
  removed, and a logged-in user cannot be removed.
- **Light preview** toggles light tokens; resizing below 760 pixels switches to
  the Sections navigation and stacked rows.
- Deep links: `#users` (other route IDs show placeholders);
  `?theme=light`, `?role=standard`, `?state=unavailable|offline`,
  `?dialog=add|avatar|password|user|reset|remove|auth` (with `&user=mika` for
  user-scoped dialogs).

All people, avatars and passwords are fictional. Service actions show preview
feedback only. This prototype does not implement GTK, AccountsService, polkit,
PAM or the production mutation lifecycle. In production the authentication
conversation belongs to the session's polkit agent, own-password changes run
through the session's PAM conversation, and Settings never sees password text.

## Static captures and verification

The five PNG files are browser-rendered captures of this prototype. Desktop
captures use a 1440 × 1040 viewport; the narrow capture uses 560 × 1050.
Captured with headless Firefox (no Chromium/Playwright in this environment):

```sh
base="file://$PWD/docs/mockups/users/index.html"
firefox --headless --screenshot docs/mockups/users/desktop.png --window-size=1440,1040 "$base"
firefox --headless --screenshot docs/mockups/users/dialogs.png --window-size=1440,1040 "$base?dialog=add"
firefox --headless --screenshot docs/mockups/users/locked.png  --window-size=1440,1040 "$base?role=standard&dialog=auth"
firefox --headless --screenshot docs/mockups/users/light.png   --window-size=1440,1040 "$base?theme=light"
firefox --headless --screenshot docs/mockups/users/narrow.png  --window-size=560,1050  "$base"
```

Verified: prototype JavaScript passes `node --check`; all five captures were
visually inspected (selection visible, dialogs open, no stray overlay, narrow
layout without horizontal overflow); local document links checked. These
checks validate the mockup only. Production behavior, accessibility and
polkit/PAM flows require the implementation testing specified in the plan.
