// ostmac_core.h — C ABI of the ostmac-core Rust staticlib.
// JSON over the boundary; every returned string freed with ostmac_free.
// Frame/media payloads travel byte+len (no base64 on the hot path);
// poll payloads are freed with ostmac_bytes_free.
#ifndef OSTMAC_CORE_H
#define OSTMAC_CORE_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// NOTE (R12 ffi-move-now B0): version/init/status/status_for/
// profile_active moved to Swift (CoreLocal); decls deleted.

// Switch the active account profile ("" = default): {ok, profile}.
// Caller frees. No network.
char *ostmac_profile_set(const char *profile);

// NOTE (R14 om-later-b18 B18): device_start/device_start_for/
// device_poll moved to Swift (DeviceAuth); decls deleted.

// Browser-capture fallback start (auth-code + PKCE, no network):
// {ok, session, authorize_url, redirect_uri, expires_in}.
// Load authorize_url in a webview; the redirect_uri hit carries ?code&state.
// Caller frees.
char *ostmac_authcode_start(void);

// Browser-capture complete: session + intercepted callback URL (or raw
// query). Verifies state, exchanges the code, saves tokens:
// {ok, status:"complete", tokens} or {ok:false}. Parse/state failures
// keep the session (retryable); success drops it. Caller frees.
char *ostmac_authcode_complete(const char *session, const char *callback);

// Drop one pending browser session: {ok, cancelled}. Caller frees.
char *ostmac_authcode_cancel(const char *session);

// Browser-capture start for one account profile (exchanged tokens land
// there). No network. Caller frees.
char *ostmac_authcode_start_for(const char *profile);

// NOTE (R14 om-later-b4 B4): whoami/teams/chats moved to Swift
// (CoreReads); decls deleted.

// Create (or re-open) a 1:1 chat with one user ref, AAD id or UPN
// (Graph POST /me/chats, requires sign-in): {ok,chat:{id,name,
// is_group,...}} (name empty: Graph sends no 1:1 topic — callers
// name the thread after the peer). Caller frees.
char *ostmac_chat_create_one_to_one(const char *user);

// Create one standard channel in a team (Graph POST, requires sign-in):
// {ok,channel:{id,name}}. description may be NULL (no description).
// Caller frees.
char *ostmac_channel_create(
    const char *team_id, const char *name, const char *description);

// Rename / re-describe one channel (Teams middle tier PATCH, requires sign-in):
// {ok}. name and description may be NULL (unchanged); a blank
// description clears it. Caller frees.
char *ostmac_channel_update(
    const char *team_id, const char *channel_id,
    const char *name, const char *description);

// Delete one channel (Teams middle tier DELETE, requires sign-in): {ok}.
// Caller frees.
char *ostmac_channel_delete(const char *team_id, const char *channel_id);

// Create one channel of any membership type (Graph POST, requires
// sign-in): {ok,channel:{id,name,...}}. description and
// membership_type may be NULL (standard); owners_json may be NULL (a
// JSON array of user ids/UPNs for private/shared). Caller frees.
char *ostmac_channel_create_typed(
    const char *team_id, const char *name, const char *description,
    const char *membership_type, const char *owners_json);

// Archive one channel (Graph async POST, requires sign-in): {ok}.
// Re-read the channel (is_archived) to confirm. Caller frees.
char *ostmac_channel_archive(const char *team_id, const char *channel_id);

// Restore one archived channel (Graph POST, requires sign-in): {ok}.
// Caller frees.
char *ostmac_channel_unarchive(const char *team_id, const char *channel_id);

// List one private/shared channel's members (Graph GET, requires
// sign-in): {ok,members:[...]}. Caller frees.
char *ostmac_channel_members(const char *team_id, const char *channel_id);

// Add one user to a private/shared channel (Graph POST, requires
// sign-in): {ok,member:{...}}. owner nonzero grants the owner role.
// Caller frees.
char *ostmac_channel_member_add(
    const char *team_id, const char *channel_id,
    const char *user, unsigned char owner);

// Remove one membership from a private/shared channel (Graph DELETE,
// requires sign-in): {ok}. Caller frees.
char *ostmac_channel_member_remove(
    const char *team_id, const char *channel_id, const char *member_id);

// Join one team by id (self-enroll): {ok, team_id}. Caller frees.
char *ostmac_team_join(const char *team_id);

// Search public (joinable) teams by name (core-b): {ok,query,source,
// teams:[{id,name,description?,visibility}]}. Joined teams included;
// join a hit with ostmac_team_join(id). limit clamped 1..25. Caller frees.
char *ostmac_team_search(const char *query, int limit);

// Create one standard team (Teams middle tier POST, requires sign-in):
// {ok,team:{id,name,channels},polls,elapsed_ms}. description may be
// NULL (no description). Caller frees.
char *ostmac_team_create(const char *name, const char *description);

// One channel's pinned tabs JSON, read-only: {ok, channel_id, tabs}. Caller frees.
char *ostmac_tabs(const char *channel_id);
// One chat's pinned tabs JSON, read-only: {ok, chat_id, tabs}. Caller frees.
char *ostmac_chat_tabs(const char *chat_id);
// TABS-MGMT: add/rename/remove channel + chat tabs: {ok, tab} / {ok, tab_id}.
// app_id/url may be NULL (website default / no configuration). Caller frees.
char *ostmac_channel_tab_add(const char *channel_id, const char *display_name, const char *app_id, const char *url);
char *ostmac_channel_tab_rename(const char *channel_id, const char *tab_id, const char *display_name);
char *ostmac_channel_tab_remove(const char *channel_id, const char *tab_id);
char *ostmac_chat_tab_add(const char *chat_id, const char *display_name, const char *app_id, const char *url);
char *ostmac_chat_tab_rename(const char *chat_id, const char *tab_id, const char *display_name);
char *ostmac_chat_tab_remove(const char *chat_id, const char *tab_id);
// WHITEBOARD-BUILD: Azure boards over the RE-mapped REST+ODSP surface.
// list/show/share/perms/content/join/fluid_enabled need sign-in; tab_urls
// is pure (no network). join never returns the socket token itself.
// Caller frees every string.
char *ostmac_whiteboard_list(void);
char *ostmac_whiteboard_create(const char *title);
char *ostmac_whiteboard_show(const char *board_id);
char *ostmac_whiteboard_share(const char *board_id);
char *ostmac_whiteboard_my_perms(const char *board_id);
char *ostmac_whiteboard_content(const char *board_id, const char *cursor);
char *ostmac_whiteboard_join(const char *site_url, const char *drive_id, const char *item_id, const char *auth_header, const char *display_name);
char *ostmac_whiteboard_tab_urls(const char *board_id, const char *token, const char *board_web_url);
char *ostmac_whiteboard_fluid_enabled(const char *site_url, const char *drive_id);
/* APPHOST: app catalog + token broker. NULL profile = active. Tokens only
   inside the returned JSON; never log it. */
char *ostmac_app_catalog_for(const char *profile);
char *ostmac_app_identity_for(const char *profile);
char *ostmac_token_for_scope_for(const char *profile, const char *scopes);
char *ostmac_naa_token_for(const char *profile, const char *client_id,
                           const char *scopes, const char *origin);
/* APPHOST-B2: app store (read-only) + personal install (REMOTE WRITE,
   confirm in the UI first). {ok, sections, apps} / {ok, apps} / {ok}. */
char *ostmac_app_store_for(const char *profile);
char *ostmac_app_search_for(const char *profile, const char *query);
char *ostmac_app_install_for(const char *profile, const char *app_id);
// APPHOST-B3 (read-only): manifests of a team's installed apps plus the
// catalog ids in ids_json (JSON array) -> {ok, apps:[manifest]}; and the
// SharePoint URLs tab placeholders use -> {ok, root?, my_site?, team_site?}.
// team_id / group_id may be null. Caller frees.
char *ostmac_team_app_definitions_for(const char *profile, const char *team_id, const char *ids_json);
char *ostmac_app_sites_for(const char *profile, const char *group_id);

// One team's roster JSON: {ok, team_id, members:[{id, display_name,
// user_id?, email?, roles, is_owner}]} (requires sign-in). Caller frees.
char *ostmac_team_members(const char *team_id);

// One team's member permissions + General channel id (read-only):
// {ok, team_id, allow_delete_channels|null, allow_create_update_channels|null,
// primary_channel_id|null}. Caller frees.
char *ostmac_team_settings(const char *team_id);

// TEAMMOD: one channel's moderation settings (beta Graph read):
// {ok, team_id, channel_id, user_new_message_restriction|null,
// reply_restriction|null, allow_bots|null, allow_connectors|null}.
// Caller frees.
char *ostmac_channel_moderation(const char *team_id, const char *channel_id);

// TEAMMOD: set one channel's moderation restrictions (chat-service
// thread-property PUT):
// {ok}. posts/replies may be NULL (unchanged); at least one must change.
// Caller frees.
char *ostmac_channel_moderation_update(
    const char *team_id, const char *channel_id,
    const char *posts, const char *replies);

// TEAMMOD: one team's privacy (backing-group visibility read):
// {ok, team_id, visibility|null}. Caller frees.
char *ostmac_team_visibility(const char *team_id);

// TEAMMOD: flip one team's privacy (nonzero = Private): {ok, team_id,
// visibility} (read back). Caller frees.
char *ostmac_team_visibility_update(const char *team_id, int make_private);

// TEAM-ADMIN: rename / re-describe one team (backing-group PATCH):
// {ok, team_id}. name/description may be NULL (unchanged). Caller frees.
char *ostmac_team_update(
    const char *team_id, const char *name, const char *description);

// TEAM-ADMIN: set one team's picture (base64 JPEG/PNG): {ok, team_id}.
// Caller frees.
char *ostmac_team_photo(const char *team_id, const char *base64);

// TEAM-ADMIN: archive one team (async server-side; re-list to confirm):
// {ok, team_id}. Caller frees.
char *ostmac_team_archive(const char *team_id);

// TEAM-ADMIN: restore one archived team: {ok, team_id}. Caller frees.
char *ostmac_team_unarchive(const char *team_id);

// TEAM-ADMIN: delete one team (irreversible): {ok, team_id}.
// Caller frees.
char *ostmac_team_delete(const char *team_id);

// Add one user (id or UPN) to a team; owner nonzero grants the owner
// role. Returns {ok, member}. Caller frees.
char *ostmac_team_member_add(const char *team_id, const char *user, int owner);

// Remove one membership id from a team. Returns {ok, team_id,
// member_id}. Caller frees.
char *ostmac_team_member_remove(const char *team_id, const char *member_id);

// Message history JSON for one chat (requires sign-in). Caller frees.
char *ostmac_messages(const char *chat_id, int limit);

// Older history page: page_token is the previous response's opaque cursor.
// Caller frees.
char *ostmac_messages_page(const char *chat_id, const char *page_token, int limit);

// Teams message search (Graph /search/query, one from/size window):
// {ok,query,from,size,total?,more,next_from?,hits:[{message_id,chat_id,
// team_id?,channel_id?,sender,timestamp,preview,subject?}]}. chat_id is
// the conversation to open (channel id for channel hits). Empty query
// is rejected pre-network; size clamps to 1..=25 (<=0 means 25).
// Requires sign-in. Caller frees.
char *ostmac_search(const char *query, int from, int size);

// Post one message to a chat. Caller frees.
char *ostmac_send(const char *chat_id, const char *text);
// §106 (SENDFIX): idempotent posts. `client_message_id` is the caller's
// idempotency key (blank = fresh); retries reuse it. Success adds `id`
// (server id when the answer named it) and `client_message_id`. Caller frees.
char *ostmac_send_idem(const char *chat_id, const char *text, const char *client_message_id);
char *ostmac_reply_idem(const char *chat_id, const char *parent_id, const char *parent_sender,
                        const char *parent_text, const char *text, const char *client_message_id);
char *ostmac_thread_reply_idem(const char *channel_id, const char *root_id, const char *text,
                               const char *client_message_id);
// COMPOSER-B: idempotent posts with importance (`high`/`urgent`, empty =
// normal), subject (empty = absent), and broadcast mentions (`mentions_json`
// `[{token,id,display,kind}]`, empty/bad = none). New params tolerate NULL.
// Caller frees.
char *ostmac_send_idem_opts(const char *chat_id, const char *text, const char *client_message_id,
                            const char *importance, const char *subject, const char *mentions_json);
char *ostmac_reply_idem_opts(const char *chat_id, const char *parent_id, const char *parent_sender,
                             const char *parent_text, const char *text, const char *client_message_id,
                             const char *importance, const char *subject, const char *mentions_json);
char *ostmac_thread_reply_idem_opts(const char *channel_id, const char *root_id, const char *text,
                                    const char *client_message_id, const char *importance,
                                    const char *subject, const char *mentions_json);
// PRAISE: post a Praise card (`badge` wire token, `recipient`, `note`;
// `note`/`sender` tolerate NULL/empty). Empty badge/recipient/chat id
// is an arg error. Same idempotency contract as ostmac_send_idem.
// Caller frees.
char *ostmac_send_praise_idem(const char *chat_id, const char *badge, const char *recipient,
                              const char *note, const char *sender, const char *client_message_id);
// LOOPBUILD: Loop/Fluid components. shapes is pure (no network):
// {ok, cards, body, body_string} for one component URL + text.
// send posts the E1 embed (same idempotency contract as
// ostmac_send_idem); create/page_create/page_read run C1/C4/S1.
// Transports are live-unproven (phase-2 plan). Caller frees.
char *ostmac_loop_shapes(const char *component_url, const char *text);
char *ostmac_loop_send_idem(const char *chat_id, const char *component_url,
                            const char *text, const char *client_message_id);
char *ostmac_loop_create(const char *site, const char *drive_id, const char *folder,
                         const char *file_name, const char *snapshot_body,
                         const char *share_query);
char *ostmac_loop_page_create(const char *site, const char *drive_id, const char *title,
                              const char *content_type, const char *content_value,
                              const char *path);
char *ostmac_loop_page_read(const char *host, const char *drive_id, const char *item_id);
// Stickers: send a local PNG as a sticker (AMS upload + sticker
// message). `label` NULL/empty = "Sticker"; `client_message_id`
// blank = fresh. Caller frees.
char *ostmac_sticker_send(const char *chat_id, const char *png_path, const char *label,
                          const char *client_message_id);
// §106 verify: {ok, found, message?} — newest page searched by client
// message id (a timed-out send checks before Failed/re-post). Caller frees.
char *ostmac_find_client_message(const char *chat_id, const char *client_message_id);

// Add one emoji reaction to a message. Caller frees.
char *ostmac_react(const char *chat_id, const char *message_id, const char *emoji);

// Remove one emoji reaction from a message. Caller frees.
char *ostmac_react_remove(const char *chat_id, const char *message_id, const char *emoji);

// Post one quote reply to a chat message: parent_id is the quoted
// message id, parent_sender/parent_text attribute the quote block
// (blank sender/text fall back to "?"/parent id in core).
// Returns {ok, chat_id}. Caller frees.
char *ostmac_reply(
    const char *chat_id, const char *parent_id,
    const char *parent_sender, const char *parent_text,
    const char *text);

// Post one reply into a channel thread (core-a): posts to the reply
// chain <channel_id>;messageid=<root_id>, not a new top-level post.
// channel_id must be a channel (19:...@thread.tacv2/.skype).
// Returns {ok, chat_id, root_id}. Caller frees.
char *ostmac_thread_reply(
    const char *channel_id, const char *root_id, const char *text);

// One chat's roster (core-a): {ok, chat_id, source:"graph"|"chatsvc",
// members:[{mri, user_id?, display_name, email?, roles, is_owner}]}.
// Graph first, chat-service fallback (names may be ""). Caller frees.
char *ostmac_chat_members(const char *chat_id);

// Create a group chat (core-a G5, Graph POST /chats): users_json is a
// JSON array of user refs (AAD ids or UPNs; self added by core); topic
// may be NULL. {ok, chat:{id, name, is_group, ...}}. Caller frees.
char *ostmac_chat_create_group(const char *users_json, const char *topic);

// Edit one own message: {ok, chat_id, message_id}. Caller frees.
char *ostmac_edit(const char *chat_id, const char *message_id, const char *text);

// Delete one own message: {ok, chat_id, message_id}. Caller frees.
char *ostmac_delete(const char *chat_id, const char *message_id);

// Leave one group chat (remove self from the thread roster):
// {ok, chat_id}. Caller frees.
char *ostmac_leave(const char *chat_id);

// GAPL2: rename one group chat (blank topic clears the name):
// {ok, chat_id, topic}. 1:1 chats refused. Caller frees.
char *ostmac_chat_rename(const char *chat_id, const char *topic);

// GAPL2: add people (JSON array of UPN / AAD id / MRI) to one group chat;
// history_mode "none" | "days" | "all" (history_days for "days"):
// {ok, chat_id, results:[{user, ok, error?}]}. Caller frees.
char *ostmac_chat_members_add(const char *chat_id, const char *users_json,
                              const char *history_mode, uint32_t history_days);

// GAPL2: remove one other person from a group chat (self refused; use
// leave): {ok, chat_id, user}. Caller frees.
char *ostmac_chat_member_remove(const char *chat_id, const char *user);

// Mute (alerts "false") or unmute one chat: {ok, chat_id, muted}. Caller frees.
char *ostmac_set_chat_muted(const char *chat_id, bool muted);

// Hide or unhide one chat (chat service properties): {ok, chat_id, hidden}.
// Caller frees.
char *ostmac_set_chat_hidden(const char *chat_id, bool hidden);

// Read-only chat folders (Favorites + user folders):
// {ok, folders:[{id, name, folder_type, item_ids}]}. Caller frees.
char *ostmac_chat_folders(void);

// Move one chat into a Teams chat folder (folder_id "" = out of every
// folder), verified: the folders after the move, same shape as
// ostmac_chat_folders, or {ok:false}. Caller frees.
char *ostmac_chat_folder_move(const char *chat_id, const char *folder_id);

// Mark one conversation read up to a message (consumption horizon PUT):
// {ok, chat_id, message_id}. Caller frees.
char *ostmac_mark_read(const char *chat_id, const char *message_id);

// Peer read positions for one thread:
// {ok, thread_id, receipts:[{user, message_id, horizon}]}. Caller frees.
char *ostmac_receipts(const char *thread_id);

// Fetch one inline-image URL: {ok, data_base64, content_type?}.
// Microsoft media hosts attach the Skype token; public hosts fetch
// without auth. https only. Requires sign-in for auth'd hosts.
// Caller frees.
char *ostmac_media_fetch(const char *url);

// FIXPACK F7: the first `max_bytes` of an https image URL within
// `timeout_ms` (HTTP Range; an image-header probe for the viewer's open
// size), same envelope as ostmac_media_fetch. Never cached: the bytes are
// a prefix. Caller frees.
char *ostmac_media_head(const char *url, uint32_t max_bytes, uint32_t timeout_ms);

// Shared files JSON for one chat/channel (requires sign-in). Caller frees.
char *ostmac_files(const char *chat_id, int limit);

// Shared files, optionally including folders (om-i5-folders):
// include_folders nonzero keeps folder driveItems (each is_folder).
// Same {ok, chat_id, files} envelope. Caller frees.
char *ostmac_files_opts(const char *chat_id, int limit, int include_folders);

// Shared files with a caller-known team id for channel ids (launch-r2):
// skips the channel->team scan (joinedTeams + one channels call per
// team). Null/empty team_id scans as before. Caller frees.
char *ostmac_files_opts_team(const char *chat_id, int limit, int include_folders,
                             const char *team_id);

// The files one message shares (its reference attachments; each file's
// attachment_id = the body's <attachment id>). Same {ok, chat_id, files}
// envelope. Caller frees.
char *ostmac_message_files(const char *chat_id, const char *message_id);

// A chat's server-side pinned messages (OstMac §84): {ok, chat_id,
// source:"chatsvc"|"graph", pins:[{message_id, sender?, preview?, time?,
// pinned_by?, pinned_at?, graph_pin_id?}]}. Chat-service thread first,
// Graph fallback. GETs only. Caller frees.
char *ostmac_chat_pinned_messages(const char *chat_id);

// Unpin one Graph-sourced pin (Graph DELETE
// /chats/{id}/pinnedMessages/{pin_id}): {ok, chat_id, pin_id}. Caller frees.
char *ostmac_chat_unpin_message(const char *chat_id, const char *pin_id);

// C6 SERVER-STATE: pin one message for everyone (thread `pinnedItems`
// PUT): {ok, chat_id, message_id}. Caller frees.
char *ostmac_chat_pin_message(const char *chat_id, const char *message_id);

// C6 SERVER-STATE: unpin one message for everyone (thread `pinnedItems`
// PUT minus the message): {ok, chat_id, message_id}. Caller frees.
char *ostmac_chat_unpin_thread_message(const char *chat_id, const char *message_id);

// One folder's children by drive+item id (requires sign-in): files AND
// subfolders, unfiltered. Returns {ok, drive_id, item_id, files}.
// Caller frees.
char *ostmac_files_children(const char *drive_id, const char *item_id, int limit);

// Recently accessed files across OneDrive + SharePoint (top10-files,
// requires sign-in). limit<=0 means 25. Returns {ok, files:[...]}
// (Shared-tab row shape, files only). Caller frees.
char *ostmac_files_recents(int limit);

// Upload a local file to a chat/channel + post reference message
// (<=4 MB one PUT, larger via a resumable upload session).
// Returns {ok, file}. Caller frees.
char *ostmac_files_upload(const char *chat_id, const char *path);
// §106: chat file send with a caller-owned client message id; a Retry passes
// the same id with verify_first=1 (a landed file message is not re-posted).
char *ostmac_files_upload_idem(const char *chat_id, const char *path,
                               const char *client_message_id, int verify_first);

// Meeting recordings, newest first (OneDrive + channel Recordings
// folders, requires sign-in). limit<=0 means 50. Returns
// {ok,recordings:[{id,name,size,mime?,web_url?,download_url?,
// drive_id?,created?,modified?,duration_ms?,source}]}. Caller frees.
char *ostmac_recordings_list(int limit);

// One recordings search window (requires sign-in). limit<=0 means 50.
// Returns {ok,query,recordings:[...]} (same row shape). Caller frees.
char *ostmac_recordings_search(const char *query, int limit);

// Meeting transcripts, newest first (OneDrive + channel Recordings
// folders, requires sign-in). limit<=0 means 50. Returns
// {ok,transcripts:[{id,name,size,mime?,web_url?,drive_id?,created?,
// modified?,source}]}. Caller frees.
char *ostmac_transcripts_list(int limit);

// One transcripts search window (requires sign-in). limit<=0 means 50.
// Returns {ok,query,transcripts:[...]} (same row shape). Caller frees.
char *ostmac_transcripts_search(const char *query, int limit);

// RECAP2: one meeting's recap, read the way Teams reads it (GET only).
// Every call returns {ok:false,error,detail} on a failed read. Caller frees.
// Recap-bearing meeting-chat messages (recording/transcript/Loop links) and
// the meeting-artifacts resources: {ok,messages:[{id,messagetype,content,
// composetime}],pages,complete,meeting,collab:{ok,resources}|{ok:false,error}|null}.
char *ostmac_meeting_recap_sources(const char *thread_id);
// The organizer's recording; arg = JSON {file_url?,drive_id?,item_id?}: {ok,item:{recording row}}.
char *ostmac_meeting_recap_recording(const char *file_url);
// The newest transcript; arg = JSON {file_url?,drive_id?,item_id?,location?}: {ok,found,content?}.
char *ostmac_meeting_recap_transcript(const char *file_url);
// Meeting notes content (Loop page HTML snapshot); arg = JSON
// {url,drive_id?,item_id?}: {ok,html} (html null: a Loop page address).
char *ostmac_meeting_recap_notes(const char *target);
// Intelligent recap; file_url = the recording as JSON {file_url?,drive_id?,item_id?}
// (or a bare address): {ok,available,notes?,follow_ups?,reason?}.
char *ostmac_meeting_recap_ai(const char *thread_id, const char *file_url);
// Diagnostic (RECAP_FIELDS_LIVE probe): field NAMES, counts and status codes
// of one meeting chat's recap sources; never values.
char *ostmac_meeting_recap_field_shape(const char *thread_id);

// COPILOT-BUILD: Copilot chat on the SignalR ChatHub transport (free tier).
// Taiger licence read: {ok,status,is_eap,is_debug,licensed,reason?,error?}.
// Caller frees.
char *ostmac_copilot_license_status(void);
// Start one chat turn; arg = {"prompt",conversation_id?} or a bare prompt:
// {ok,turn_id} or {ok:false,error,code?} (code "auth" = sign in first).
// Caller frees.
char *ostmac_copilot_chat_start(const char *prompt);
// Drain one turn: {ok,turn_id,text,done,progress?,answer?,error?} (text is
// cumulative: replace, don't append). Caller frees.
char *ostmac_copilot_chat_poll(const char *turn_id);
// Cancel one turn (idempotent): {ok}. Caller frees.
char *ostmac_copilot_chat_stop(const char *turn_id);

// Create a view-only sharing link for one driveItem (Graph createLink).
// scope NULL/empty = organization (org-only); "anonymous" = anyone link.
// Returns {ok, link, scope}. Caller frees.
char *ostmac_files_link(const char *drive_id, const char *item_id, const char *scope);

// Current upload progress (pure read, no network, never fails):
// {ok, uploaded, total, percent, active}. Poll while an upload
// spinner runs. Caller frees.
char *ostmac_files_upload_progress(void);

// Download one driveItem's content to dest path.
// Returns {ok, path, bytes}. Caller frees.
char *ostmac_files_download(const char *drive_id, const char *item_id, const char *dest);

// Version history for one driveItem (requires sign-in):
// {ok, drive_id, item_id, versions:[{id,size,modified?,modified_by?}]},
// newest first. Caller frees.
char *ostmac_file_versions(const char *drive_id, const char *item_id);

// Restore one version as current (Graph restoreVersion action).
// Returns {ok, drive_id, item_id, version_id}. Caller frees.
char *ostmac_file_version_restore(
    const char *drive_id, const char *item_id, const char *version_id);

// Download one old version's content to dest path.
// Returns {ok, path, bytes}. Caller frees.
char *ostmac_file_version_download(
    const char *drive_id, const char *item_id,
    const char *version_id, const char *dest);

// Rename one driveItem (PATCH name). Returns {ok, file}. Caller frees.
char *ostmac_files_rename(const char *drive_id, const char *item_id, const char *new_name);

// Move one driveItem to another folder (same drive). Returns {ok, file}.
// Caller frees.
char *ostmac_files_move(const char *drive_id, const char *item_id, const char *dest_folder_id);

// Copy one driveItem to another folder (same drive, async server-side).
// new_name may be NULL to keep the source name. Returns {ok, monitor}.
// Caller frees.
char *ostmac_files_copy(const char *drive_id, const char *item_id, const char *dest_folder_id, const char *new_name);

// Create a subfolder under parent_id (POST .../children). Returns
// {ok, file} (the folder). Caller frees.
char *ostmac_files_mkdir(const char *drive_id, const char *parent_id, const char *name);

// Delete one driveItem. Returns {ok, id}. Caller frees.
char *ostmac_files_delete(const char *drive_id, const char *item_id);

// OneDrive file search by name/content (requires sign-in): one $top
// window (limit<=0 means 25). Returns {ok, query, files:[SharedFile]}.
// Caller frees.
char *ostmac_file_search(const char *query, int limit);

// Directory people search by display name (requires sign-in): one $top
// window (limit<=0 means 25). Returns {ok, query, people:[TeamMember]}
// (roles empty: directory hits carry no team role). Caller frees.
char *ostmac_people_search(const char *query, int limit);

// To Do lists JSON (requires sign-in): {ok,lists:[{id,name,wellknown?}]}.
// Caller frees.
char *ostmac_reminders(void);

// Tasks for one To Do list: {ok,list_id,tasks:[{id,title,status,
// importance,due?,reminder?,completed}]}. Caller frees.
char *ostmac_reminder_tasks(const char *list_id, int limit);

// Create one task in a list: {ok,task}. Caller frees.
char *ostmac_reminder_add(const char *list_id, const char *title);

// Mark one task completed: {ok,task}. Caller frees.
char *ostmac_reminder_done(const char *list_id, const char *task_id);

// Reopen one completed task (not started again): {ok,task}. Caller frees.
char *ostmac_reminder_reopen(const char *list_id, const char *task_id);

// Planner: one team's plans (group id == team id, requires sign-in):
// {ok,group_id,plans:[{id,title}]}. Caller frees.
char *ostmac_planner_plans(const char *group_id);

// Planner: one plan's buckets: {ok,plan_id,buckets:[{id,plan_id,name}]}.
// Caller frees.
char *ostmac_planner_buckets(const char *plan_id);

// Planner: one plan's tasks (limit<=0 means 100):
// {ok,plan_id,tasks:[{id,plan_id,bucket_id,title,percent,completed,
// priority?,due?,etag}]}. Caller frees.
char *ostmac_planner_tasks(const char *plan_id, int limit);

// Planner: create one task in a bucket: {ok,task}. Caller frees.
char *ostmac_planner_add(const char *plan_id, const char *bucket_id,
                         const char *title);

// Planner: complete one task (percentComplete 100, If-Match etag):
// {ok,task}. Caller frees.
char *ostmac_planner_done(const char *task_id, const char *etag);

// Planner: reopen one task (percentComplete 0, If-Match etag): {ok,task}.
// Caller frees.
char *ostmac_planner_reopen(const char *task_id, const char *etag);

// Planner: assign (assign!=0) or unassign one user on one task
// (assignments PATCH, If-Match etag): {ok,task}. Task JSON carries
// "assignees":[user ids]. Caller frees.
char *ostmac_planner_assign(const char *task_id, const char *etag,
                            const char *user_id, int assign);

// Planner depth: set (on!=0) or clear one label 1-6 on a task: {ok,task}.
// Caller frees.
char *ostmac_planner_labels(const char *task_id, const char *etag,
                            int category, int on);

// Planner depth: rename plan labels from a {"1":"Red"} object string:
// {ok,plan}. Caller frees.
char *ostmac_planner_plan_categories(const char *plan_id,
                                     const char *names_json);

// Planner depth: one task's details:
// {ok,task_id,details:{etag,description,preview?,checklist:[{id,title,
// checked}],references:[{url,alias}]}}. Caller frees.
char *ostmac_planner_details(const char *task_id);

// Planner depth: add/update (remove==0) or remove one checklist item
// (empty item_id creates): {ok}. Caller frees.
char *ostmac_planner_checklist(const char *task_id, const char *etag,
                               const char *item_id, const char *title,
                               int checked, int remove);

// Planner depth: set a task's description: {ok}. Caller frees.
char *ostmac_planner_description(const char *task_id, const char *etag,
                                 const char *description);

// Planner depth: attach (attach!=0) or detach one URL reference: {ok}.
// Caller frees.
char *ostmac_planner_reference(const char *task_id, const char *etag,
                                const char *url, const char *alias,
                                int attach);

// Planner depth: delete one task (If-Match etag): {ok}. Caller frees.
char *ostmac_planner_task_delete(const char *task_id, const char *etag);

// Planner depth: create one plan under a group (team): {ok,plan}.
// Caller frees.
char *ostmac_planner_plan_create(const char *group_id, const char *title);

// Planner depth: delete one plan: {ok}. Caller frees.
char *ostmac_planner_plan_delete(const char *plan_id);

// Planner depth: create one bucket in a plan: {ok,bucket}. Caller frees.
char *ostmac_planner_bucket_create(const char *plan_id, const char *name);

// Planner depth: post one Planner comment (group thread reply): {ok}.
// Caller frees.
char *ostmac_planner_comment(const char *group_id, const char *thread_id,
                             const char *text);

// Planner depth: read a plan thread's posts (Planner comments):
// {ok,group_id,thread_id,posts:[{id,kind?,content,received?}]}.
// Caller frees.
char *ostmac_planner_comments(const char *group_id, const char *thread_id);

// NOTE (R14 om-later-b4 B4): meetings/presence moved to Swift
// (CoreReads); decls deleted.
// NOTE (R12 ffi-move-now B1): meeting_join_parse moved to Swift
// (JoinParse); decl deleted.

// Week-window meetings JSON (Graph calendarView [week_start,
// week_start+days], requires sign-in): {ok,week_start,days,
// meetings:[{id,subject,start?,end?,join_url?,organizer?,
// organizer_email?,is_organizer,is_online}]}. week_start<=0 means now; days<=0 means 7. Caller frees.
char *ostmac_cal_week(long long week_start, int days, int limit);

// Schedule one meeting (requires sign-in + Calendars.ReadWrite):
// {ok,event:{...}}. online!=0 requests a Teams link. Caller frees.
char *ostmac_cal_schedule(
    const char *subject, const char *start, const char *end,
    const char *time_zone, int online);

// Cancel one meeting (requires sign-in): {ok,id}. Caller frees.
char *ostmac_cal_cancel(const char *event_id);

// Resolve a typed meeting ID + passcode (core-c; Graph onlineMeetings
// joinMeetingId lookup, requires sign-in + OnlineMeetings.Read):
// {ok,found:true,join_url,subject?,passcode_required} | {ok:true,
// found:false} | {ok:false,error:"passcode"|"arg"|"meetid"}. passcode
// may be NULL. Caller frees.
char *ostmac_meeting_resolve_id(const char *meeting_id, const char *passcode);

// The signed-in user's Teams tag names for Catch Up @tag mentions (CSA
// service read, requires sign-in): {ok:true,tags:[lowercased names]} |
// {ok:false,error:"tags",detail}. An empty list means the service said
// "none"; any failure is ok:false. Caller frees.
char *ostmac_catchup_tags(void);

// One team's schedule week JSON (Graph schedule API, read-only,
// requires sign-in): {ok,team_id,schedule:{enabled,time_zone,
// provision_status},shifts:[{id,user_id?,display_name,start?,end?,
// theme?,notes?,is_draft}],times_off:[...],reasons:[{id,name,
// code?}]}. Empty team_id yields {ok:false} pre-network. Caller frees.
char *ostmac_schedule_week(const char *team_id);

// Same envelope as ostmac_schedule_week, but only shifts / time off
// overlapping [start, end] (ISO-8601 date-times), filtered server-side,
// every page. Bad bounds yield {ok:false,error:"arg"} pre-network.
// Caller frees.
char *ostmac_schedule_range(const char *team_id, const char *start,
                            const char *end);

// One team's change requests of one kind ("swap"|"offer"|"timeoff"):
// {ok,team_id,kind,requests:[{id,state?,sender_shift_id?,
// receiver_user_id?,reason_id?,start?,end?,message?}]}. Unknown kind
// yields {ok:false,error:"arg"} pre-network. Caller frees.
char *ostmac_schedule_requests(const char *team_id, const char *kind);

// Create a swap request for one shift: {ok,id}. Null receiver/message
// = absent. Without Schedule.ReadWrite.All: {ok:false,error:"scope"}.
char *ostmac_schedule_swap_create(const char *team_id,
                                  const char *sender_shift_id,
                                  const char *receiver_user_id,
                                  const char *message);

// Create an offer request (give one shift to one member): {ok,id}.
// Same scope rule as the swap create.
char *ostmac_schedule_offer_create(const char *team_id,
                                   const char *sender_shift_id,
                                   const char *receiver_user_id,
                                   const char *message);

// Create a time-off request for one reason and range: {ok,id}.
// Bad bounds yield {ok:false,error:"arg"} pre-network.
char *ostmac_schedule_timeoff_request_create(const char *team_id,
                                             const char *reason_id,
                                             const char *start,
                                             const char *end,
                                             const char *message);

// Approve (approve != 0) or decline one change request (manager):
// {ok}. Unknown kind / blank id yield {ok:false,error:"arg"}.
char *ostmac_schedule_request_decide(const char *team_id,
                                     const char *kind,
                                     const char *request_id, int approve,
                                     const char *message);

// Create one draft shift (manager): {ok,id}. Null/blank user = open
// shift. Bad bounds yield {ok:false,error:"arg"} pre-network.
char *ostmac_schedule_shift_create(const char *team_id, const char *user_id,
                                    const char *start, const char *end,
                                    const char *display_name,
                                    const char *theme, const char *notes);

// Patch one shift's draft slot (manager): {ok}. All-blank fields yield
// {ok:false,error:"arg"} (nothing to update).
char *ostmac_schedule_shift_update(const char *team_id, const char *shift_id,
                                    const char *start, const char *end,
                                    const char *display_name,
                                    const char *theme, const char *notes);

// Delete one shift (manager): {ok}.
char *ostmac_schedule_shift_delete(const char *team_id,
                                    const char *shift_id);

// Create one draft time-off instance directly (manager): {ok,id}.
char *ostmac_schedule_timeoff_create(const char *team_id,
                                     const char *user_id,
                                     const char *reason_id,
                                     const char *start, const char *end);

// Publish drafts (manager): {ok}. notify != 0 notifies the team.
// Blank bounds share the whole schedule.
char *ostmac_schedule_share(const char *team_id, int notify,
                             const char *start, const char *end);

// Start background Trouter push: 0 ok, -1 running, -2 no auth, -3 rt fail.
int ostmac_trouter_start(void);

// Drain queued Trouter events as JSON. Caller frees.
char *ostmac_trouter_poll(void);

// Blocking drain: waits up to timeout_ms for the first event instead
// of returning empty immediately (0 = poll without waiting). Same
// envelope as ostmac_trouter_poll. Call off the main thread. Caller frees.
char *ostmac_trouter_poll_wait(uint64_t timeout_ms);

// Drain queued Trouter events as typed realtime messages:
// {ok, messages:[{chat_id,id,sender,text,time,is_edit,edited_id?}],
// resync, skipped}. resync=true means a trouter.message_loss frame arrived:
// the UI must re-fetch visible conversations (push had a gap; the socket is
// fine, no reconnect needed). Drains the same queue as ostmac_trouter_poll —
// use one consumer. Caller frees.
char *ostmac_trouter_poll_typed(void);

// Blocking typed drain: waits up to timeout_ms for the first event
// (0 = poll without waiting). Same envelope as
// ostmac_trouter_poll_typed. Call off the main thread. Caller frees.
char *ostmac_trouter_poll_typed_wait(uint64_t timeout_ms);

// Stop background Trouter: 0 stopped, -1 idle.
int ostmac_trouter_stop(void);

// Refresh AAD + derived tokens via the stored refresh token:
// {ok, refreshed, tokens?}. refreshed=false means no refresh token stored
// (run device flow). Caller frees. Hits network when a refresh token exists.
char *ostmac_refresh(void);

// Clear all stored tokens (sign out); drops pending device sessions.
// {ok:true} or {ok:false}. Caller frees. No network.
char *ostmac_sign_out(void);

// Sign one account profile out (clears its tokens, deletes a
// non-default profile file; other profiles untouched). Caller frees.
char *ostmac_sign_out_for(const char *profile);

// Refresh one account profile's tokens (no active switch). Same
// envelope as ostmac_refresh. Caller frees.
char *ostmac_refresh_for(const char *profile);

// Resolve a Teams MRI (8:orgid:<aad-oid>) to a Graph user:
// {ok,id,email?,display_name}. {ok:false,error:"not_found"} for unknown
// users (permanent). Caller frees. Hits network.
char *ostmac_resolve_mri(const char *mri);

// OneNote notebooks JSON: {ok,notebooks:[{id,name}]}. group_id NULL/empty
// reads the user's own; otherwise the M365 group (team) notebooks.
// Requires sign-in. Caller frees. Hits network.
char *ostmac_notes(const char *group_id);

// One notebook's sections, each with pages:
// {ok,sections:[{id,name,pages:[{id,title,updated?}]}]}. Caller frees.
char *ostmac_note_sections(const char *notebook_id, const char *group_id);

// One page's HTML content: {ok,id,title,html}. Caller frees.
char *ostmac_note_page(const char *page_id, const char *group_id);

// Append one plain-text paragraph to a page: {ok,id}. Caller frees.
char *ostmac_note_append(const char *page_id, const char *text, const char *group_id);

// Current call slot JSON: {ok, call:{id,dir,peer,peer_name,thread,
// state,controller?,started_at,detail?}|null}. Caller frees. No network.
char *ostmac_call_status(void);

// Place an outgoing call to a thread id (1:1 or channel), signaling
// only. Blocks up to timeout_secs (clamped 5..120) waiting for the
// answer: {ok,placed,accepted,rejection?,call}. Caller frees.
char *ostmac_call_place(const char *thread_id, int timeout_secs);

// Place the echo-bot test call, signaling only. Same envelope as
// ostmac_call_place. Caller frees.
char *ostmac_call_echo(int timeout_secs);

// Place an outgoing call with live media attached on acceptance:
// {ok,placed,accepted,live_media,call}. Caller frees.
char *ostmac_call_place_live(const char *thread_id, int timeout_secs);

// Place a 1:1 video call with live media (Audio + Video modalities).
// Same envelope as ostmac_call_place_live; group/channel threads fail
// with code "unsupported". Caller frees.
char *ostmac_call_place_live_video(const char *thread_id, int timeout_secs);

// Join a meeting with live media in the meeting's own call (organizer,
// tenant, reply chain from its join link). req_json: {thread_id,
// message_id?, organizer_oid?, tenant_id?, video}. Same envelope as
// ostmac_call_place_live. Caller frees.
char *ostmac_call_join_meeting(const char *req_json, int timeout_secs);

// Place the echo-bot test call with live media. Same envelope as
// ostmac_call_place_live. Caller frees.
char *ostmac_call_echo_live(int timeout_secs);

// Accept the ringing incoming call with live media:
// {ok,accepted,media_answered,live_media,call}. Caller frees.
char *ostmac_call_accept_live(void);

// Accept the ringing incoming call with live media as a video call
// (acceptedCallModalities Audio + Video). Same envelope. Caller frees.
char *ostmac_call_accept_live_video(void);

// Live media engine stats:
// {ok, media:{running,audio_sent,audio_recv,video_sent,video_recv,
// send_queued,send_dropped,recv_pending,recv_dropped,
// ice_audio,ice_video,error?,started_at}}. Caller frees. No network.
char *ostmac_call_media(void);

// Stop the live media engine: {ok, media}. Caller frees.
char *ostmac_call_media_stop(void);

// Mute/unmute the live call mic (nonzero = muted), sticky across calls:
// {ok, muted}. Stored when idle, honored by the next call. Caller frees.
// No network.
char *ostmac_call_mute(int muted);

// Select the call speaker route (NULL/"" = system default): {ok, speaker}.
// Stored always; reroutes a live call without dropping the current device
// on failure. Caller frees. No network.
char *ostmac_call_speaker(const char *name);

// Framed NAL payload (both directions): u32LE nal_count (1..=32), then
// per NAL u32LE len + raw bytes (no start codes). Total fits 4 MiB.
// Push one send-side access unit in that layout. Over-cap pushes drop
// the oldest unit. Returns {ok, queued}. Caller frees.
char *ostmac_video_send_push_bytes(const uint8_t *data, size_t len);

// Drain the oldest incoming access unit (FIFO decode order: the host
// decodes every unit; only the newest decoded picture is shown) into a
// framed NAL payload: 1 = AU present (*out set, caller frees with
// ostmac_bytes_free), 0 = none (*out NULL), -1 = null out-param.
// *dropped counts the units lost (overflow, packet loss) since the last
// poll: the host must wait for a keyframe after any loss, because a
// reference it never decoded cannot be repaired by draining faster.
int ostmac_video_poll_incoming_bytes(uint8_t **out, size_t *out_len, int *dropped);

// Meeting video (meetvideo): per-source incoming queues keyed by the
// source's MSI (mixer CSRC, or the MSI subscribed into that SSRC slot),
// else its SSRC. Same FIFO + dropped contract as
// ostmac_video_poll_incoming_bytes for one source.
int ostmac_video_poll_source_bytes(uint32_t source, uint8_t **out, size_t *out_len, int *dropped);

// Video sources seen this call: {ok, sources:[{id, frames, age_ms}]}.
// Caller frees. No network.
char *ostmac_video_sources(void);

// Subscribe video sources (MS-RTP Video Source Requests): JSON array of
// MSIs in priority order (slot 0 = the large tile), max 9. Empty = the
// sender picks (1:1 peer / mixer active speaker). {ok, subscribed}.
// Caller frees.
char *ostmac_video_subscribe(const char *msis_json);

// Roster of the active placed call: {ok, call_id, updates,
// participants:[{id, name, audio_msi?, video_msi?, video_on, screen_msi?,
// screen_on, muted?, is_self}], lobby:[{id, name}], dominant_msi?,
// dominant_id?, log:[...]}. lobby = meeting lobby waiters (not in call).
// log lines are drained per read. Caller frees. No network.
char *ostmac_call_roster(void);

// Meeting lobby control on the active meeting call (organizer /
// presenter joins only; the join response carries the links).
// -> {ok:true, action, id} | {ok:false, error:"no_call"|"no_link"|
// "auth"|"arg"|"lobby", detail}. Blocks on the network. Caller frees.
char *ostmac_call_lobby_admit(const char *mri, const char *name);
char *ostmac_call_lobby_admit_all(void);
char *ostmac_call_lobby_deny(const char *mri, const char *name);

// Offline loopback: run queued send units through packetize -> SRTP ->
// depacketize -> incoming queue (no network/auth/hardware).
// {ok, units, packets, aus, nals}. Caller frees.
char *ostmac_live_loopback(void);

// Accept the ringing incoming call:
// {ok,accepted,media_answered,call}. Caller frees.
char *ostmac_call_accept(void);

// End/decline the active call: {ok,ended,call}. Caller frees.
char *ostmac_call_end(void);

// Inject the recorder bot into the connected outgoing call:
// {ok,injected,response_bytes}. Caller frees.
char *ostmac_call_record_inject(void);

// Start recording (full flow) or transcription only (nonzero):
// {ok,started,recording,transcribing,call}. Caller frees.
char *ostmac_call_record_start(int transcription_only);

// Stop recording (both legs) or transcription only (nonzero):
// {ok,stopped,transcription_only,call}. Caller frees.
char *ostmac_call_record_stop(int transcription_only);

// Meetings-plus: one meeting's attendance (first report's records):
// {ok,entries:[{display_name,role,join_dt,leave_dt,duration_secs}]} or
// {ok:false} (a scope 403 reads the same). Caller frees.
char *ostmac_meeting_attendance(const char *meeting_id);

// Meetings-plus: server capture toggles for one meeting:
// {ok,options:{allow_recording,allow_transcription,record_automatically}}
// or {ok:false}. Caller frees.
char *ostmac_meeting_capture_get(const char *meeting_id);

// Meetings-plus: write server capture toggles (body JSON naming any of
// allowRecording/allowTranscription/recordAutomatically; at least one):
// {ok,options} (the read-back) or {ok:false}. Caller frees.
char *ostmac_meeting_capture_set(const char *meeting_id, const char *body);

// Breakout rooms: pure request preview (op, coords JSON, args JSON):
// {ok,op,method,url,body} or {ok:false}. No network. Caller frees.
char *ostmac_breakout_request(const char *op, const char *coords, const char *args);

// Breakout rooms: blocking executor (op, coords JSON, args JSON):
// {ok,rooms?|room?|settings?|assignees?} or {ok:false}. Swift calls
// off-main. Caller frees.
char *ostmac_breakout_call(const char *op, const char *coords, const char *args);

// Breakout rooms: pure coords encoder (coords JSON):
// {ok,encoded} or {ok:false}. Caller frees.
char *ostmac_breakout_encode_coords(const char *coords);

// NOTE (R12 ffi-move-now B1): av_info moved to Swift (CoreLocal);
// decl deleted.

// Mic/speaker availability probe (cpal open+close, fast). Caller frees.
char *ostmac_mic_probe(void);

// Capture `seconds` (1-10, default 3) of mic + play back:
// {ok, frames, seconds, peak_db, played_back} or {ok:false, error:"no_input"}.
// Caller frees. Blocks for the capture duration.
char *ostmac_mic_test(int seconds);

// Play 1kHz tone for `msecs` (default 1000): {ok, frames} or
// {ok:false, error:"no_output"}. Caller frees. Blocks while playing.
char *ostmac_tone_play(int msecs);

// NOTE (R12 ffi-move-now B2): tone_check moved to Swift (ToneDsp);
// decl deleted.

// Audio device display names + system defaults:
// {ok, inputs[], outputs[], default_input, default_output}. Caller frees.
char *ostmac_audio_devices(void);

// Named-device mic test (NULL/"" = default):
// {ok, frames, seconds, peak_db, played_back} or
// {ok:false, error:"no_input"|"unknown_device"}. Caller frees. Blocks.
char *ostmac_mic_test_on(int seconds, const char *input, const char *output);

// Named-device tone play (NULL/"" = default output).
// Caller frees. Blocks while playing.
char *ostmac_tone_play_on(int msecs, const char *output);

// Short mic level sample for a live meter:
// {ok, peak_db, has_input} (never errors; no device -> has_input=false).
// Caller frees. Blocks ~msecs + 100ms setup.
char *ostmac_mic_level(int msecs, const char *input);

// Begin a camera run (Swift AVCapture feeds frames). Caller frees.
char *ostmac_camera_begin(int width, int height, int fps);

// Push one camera frame: raw pixels, fmt i420|nv12|bgra (420v|32bgra
// aliases). Convert failures count as drops. Returns stats JSON.
// Caller frees.
char *ostmac_camera_push_bytes(
    const uint8_t *pixels, size_t len, int width, int height, const char *fmt);

// Camera stats JSON. Caller frees.
char *ostmac_camera_stats(void);

// End the camera run. Caller frees.
char *ostmac_camera_end(void);

// Push one decoded remote I420 frame (raw bytes) for display. Caller frees.
char *ostmac_video_push_remote_bytes(
    const uint8_t *data, size_t len, int width, int height);

// Drain latest remote frame: 1 = frame (*out set, caller frees with
// ostmac_bytes_free), 0 = none (*out NULL), -1 = null out-param.
int ostmac_video_poll_remote_bytes(
    int *width, int *height, uint8_t **out, size_t *out_len);

// Black 176x144 IDR access unit as base64 NALs (VideoToolbox target).
// Caller frees.
char *ostmac_av_black_iframe(void);

// Offline call pipeline: SRTP loopback + H.264 packetize round-trip
// (no network/auth/hardware). Caller frees.
char *ostmac_call_dry_run(void);

// NOLOAD: per-request log hook. cb(method, url, status, elapsed_ms) runs
// on a core worker thread once per HTTP request (status 0 = transport
// failure / timeout); strings are valid for the call only. First
// install wins; NULL ignored.
typedef void (*ostmac_request_log_cb)(const char *method, const char *url,
                                      uint16_t status, uint64_t ms);
void ostmac_set_request_log(ostmac_request_log_cb cb);

// Free a string from any ostmac_* call. Null-safe.
void ostmac_free(char *s);

// Free a byte payload from any *_bytes poll call. Null-safe; len must
// be the length the poll reported.
void ostmac_bytes_free(uint8_t *ptr, size_t len);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif
