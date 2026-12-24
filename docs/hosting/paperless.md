# Paperless-ngx: keep statements in your own document server

A family can use its own [Paperless-ngx](https://docs.paperless-ngx.com/) server with the Statement Vault. Paperless holds the file, its OCR text and the search index. Sure keeps the financial record: account, period, balances, coverage and reconciliation.

It's optional. Without a connection, the vault works as before.

## What goes where

| Setting | What it covers | Who sets it |
| --- | --- | --- |
| Sure's file storage (`ACTIVE_STORAGE_SERVICE`) | Every file uploaded to Sure: receipts, imports, exports, logos, and statements that aren't in Paperless. Local disk, S3, Cloudflare R2 or Google Cloud Storage | The server's operator, for everyone |
| Vector store (`VECTOR_STORE_PROVIDER`) | A search copy of the text of documents in Sure, for the assistant. Statements in Paperless are searched there instead | The server's operator, for everyone |
| Paperless | One family's statements: the file, its text and its search index | A family admin, in the Statement Vault |

They work together, whichever file storage Sure uses. There are no environment variables for Paperless, because each family connects its own server.

**Supported version:** Paperless-ngx 3.0 or later. Sure is built for and tested on Paperless REST API version 10.

## Set up Paperless

1. **Create a separate, non-admin Paperless user for Sure, and use its token.** Never use a personal or superuser token, because [superusers see every document](https://docs.paperless-ngx.com/usage/#permissions).
2. **Give the user, or a group it belongs to, permission to view** documents and UI settings. Sure reads UI settings only to warn you about a superuser's token.
3. **Share only financial documents with that user or group.** A [workflow](https://docs.paperless-ngx.com/usage/#workflows) can do this for new documents, and a bulk edit for existing ones. Sharing a tag doesn't share the documents that have it.
4. **Give every other document an owner.** Paperless shows documents without an owner to every user, and files from the consume folder have no owner by default.
5. **Give Sure an address that accepts API tokens.** If a reverse proxy puts a login page in front of Paperless, use Paperless's internal address or let token requests to `/api/` through.

## Connect Sure

A family admin opens **Settings → Statement Vault**, goes to **Paperless-ngx** at the bottom, enters the address and token, and chooses **Connect**. Sure shows how many documents it can see. If that's your whole archive, go back to steps 3 and 4.

- The token is never shown again. Changing the address means entering it again.
- Once statements are linked, Sure accepts a new address only if every linked document it finds there is still the same file, because document IDs mean something on one server only.
- **Disconnect** removes the token. Statements stay in Sure, and their files open again after you reconnect.

## Use it

- **Add a statement:** choose **Add from Paperless** in the Statement Vault or on an account's Statements tab. Sure downloads the file once to read the period, balances and likely account, and doesn't keep it.
- **Import transactions:** PDF import reads the file from Paperless.
- **Ask the assistant:** document search includes Paperless, by keyword, even without an embedding model. It covers every document Sure's Paperless user can see, not only linked statements. Matching text is sent to the AI model your household uses for chat, and stays in that chat's history in Sure, like everything else the assistant looks up.

**Who sees what in Sure:** a document linked to an account is visible only to people who can see that account. Admins and members can find documents that aren't linked to a statement. Guests can't.

## Adding and deleting

With these settings off, Sure only reads from Paperless. A family admin can turn on each one under **Settings → Statement Vault**, in the Paperless-ngx section:

| Setting | Default | What it does |
| --- | --- | --- |
| Save new statements to Paperless | Off | Files uploaded to Sure, by the web, the API, the assistant or PDF import, move to Paperless. Sure removes its own copy only once Paperless has filed exactly the same file. |
| Reuse identical files | On | Before uploading, Sure looks for the same file in Paperless and links it. |
| Tag for uploads | None | Sure adds this tag to every document it uploads. Files it finds already in Paperless are linked without it. |
| Delete from Paperless too | Off | Deleting a statement also moves its document to Paperless's trash. If Paperless refuses or can't be reached, the statement stays. |
| Include resets and account deletion | Off | Resetting or deleting the family also moves its linked documents to the trash. If Paperless refuses or can't be reached, the family's data is still deleted, the documents stay in Paperless, and Sure logs a warning with how many. Delete those in Paperless yourself. |

**Permissions:** saving needs permission to add documents and view tasks in Paperless, and deleting needs permission to delete documents. A tag needs permission to view tags, and to add them if Sure should create it. Sure checks this when you change a setting.

**Tag:** type a name, and Sure says whether Paperless has that tag. If not, choose **Create tag in Paperless**. The new tag has no owner, so every Paperless user who may view tags can see it, and Paperless never adds it by itself. Sure can't find a private tag of another user, so share that tag with Sure's user before you use it. If the tag is later deleted from Paperless, uploads fail until you set it again.

**Ownership:** whatever is created with an API token belongs to that token's Paperless user, so the documents Sure uploads belong to Sure's user. To see them in Paperless yourself:

1. Set a **Tag for uploads** in Sure.
2. In Paperless, add a [workflow](https://docs.paperless-ngx.com/usage/#workflows) with the trigger **Document Added**, limited to documents that have this tag.
3. Give it an **Assignment** action that lets your user or group view the document, and edit it if you want to.

**If Paperless is down,** the file stays in Sure and the statement shows **Waiting for Paperless**. Sure tries again every five minutes until Paperless is back. If the connection breaks while the file is being sent, Sure can't tell whether it arrived, so that upload fails instead.

**If an upload fails,** the file stays in Sure and the statement shows **Not in Paperless**, with the reason and a **Try again** button. This also happens when Paperless changes the file as it arrives, for example by splitting it. Sure never sends a file twice by itself.

Paperless may still have filed a document whose upload failed. In Sure, only people who can see the statement can find it, by its filename. If Paperless renamed or split it, other admins and members can find the parts too, so delete them in Paperless.

**File types:** CSV and XLSX files that Paperless can't read stay in Sure as usual.

Unlinking a statement, deleting an account in Sure and disconnecting Paperless never delete anything in Paperless. Sure never edits a document.

## Network

- An `https://` address uses `HTTPS_PROXY`, then `HTTP_PROXY`, unless `NO_PROXY` covers it. See [Outbound proxy](ai.md#outbound-proxy).
- An `http://` address connects directly, because a proxy would look up the host itself and bypass Sure's address check. Managed installs accept only `https://`.
- If Sure uses [Pipelock](pipelock.md) and Paperless is on your local network, add the Paperless host to `NO_PROXY`. Pipelock blocks private addresses by default.
- Self-hosted installs may use private addresses. Cloud metadata addresses are always blocked.

## Troubleshooting

| Message | What to check |
| --- | --- |
| Paperless answered with a redirect or a web page | The address needs `https://`, or a login page is in front of Paperless (step 5) |
| Paperless didn't accept the API token | Copy the token again from Sure's user in Paperless |
| Paperless couldn't be reached | The address, the certificate and your proxy settings |
| Doesn't offer API version 10 | Update to Paperless-ngx 3.0 or later |
| Sure's Paperless user needs these permissions first | Give Sure's user, or its group, the permissions named |
| This file is over the size limit | Statements can be up to 25 MB. A reverse proxy in front of Paperless may allow less: nginx allows 1 MB unless you raise `client_max_body_size` |
| A statement shows **Missing** | The document was deleted in Paperless, or is no longer shared with Sure's user. After a move to another household, the first household may have been deleted too. The statement keeps its figures. To use the file again, delete the statement and add it once more |

## Limits

- Search matches words, not meaning. Paperless 3 can build a semantic index, but its API has no way to search it.
- Paperless doesn't mark where pages end, so the assistant reads a document as one long page.
