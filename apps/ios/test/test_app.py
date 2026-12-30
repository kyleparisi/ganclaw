"""Drives the iOS app through its control server against the fake ganclaw.

UI steps go through /tap (the real accessibility elements on screen);
things a simulator can't do by tapping (pick photos, speak) go through
intent routes. Each test leaves screenshots in ARTIFACTS for review.
"""
import base64
import time

import requests

from conftest import last_agent_reply, wait_for


def test_control_server_requires_its_key(app):
    assert requests.get(app.url + "/state", timeout=5).status_code == 401
    assert requests.get(app.url + "/state", headers={"Authorization": "Bearer nope"}, timeout=5).status_code == 401
    assert app.get("/state").status_code == 200


def test_pairing(app, fake):
    if app.state()["connection"] != "unpaired":
        app.post("/unpair")
    app.wait_screen("pair")
    assert "pair.submit" in app.ids()
    app.screenshot("01-pair")

    r = app.post("/pair", {"server": fake.url, "code": "WRNG-CODE"}, ok=False)
    assert r["ok"] is False
    assert "pairing code" in app.state()["pairing"]["error"]
    wait_for(lambda: app.element("pair.error"), what="error on screen")

    app.post("/pair", {"server": fake.url, "code": fake.code()})
    app.wait_screen("inbox")
    wait_for(lambda: app.state()["connection"] == "connected", timeout=15, what="websocket")
    wait_for(lambda: app.state()["agents_loaded"], what="agents loaded")
    s = app.state()
    assert {a["name"] for a in s["agents"]} == {"builder", "infra", "mailbox", "research", "trader"}


def test_inbox_matches_the_design(paired, fake):
    app = paired
    rows = app.state()["inbox_rows"]
    assert rows[0] == "infra", "the agent waiting on an approval comes first"
    assert rows[-1] == "builder", "agents that never talked come last"
    ids = app.ids()
    for agent in rows:
        assert f"inbox.row.{agent}" in ids
    assert "inbox.jobs" in ids, "scheduled jobs row"
    assert "inbox.drive" in ids and "inbox.talk" in ids
    app.screenshot("02-inbox")

    app.tap("filter.needsYou")
    wait_for(lambda: app.state()["inbox_rows"] == ["infra"], what="needs-you filter")
    app.tap("filter.jobs")
    wait_for(lambda: app.element("jobs.row.nightly-log-check"), what="jobs list")
    app.screenshot("03-inbox-jobs")
    app.tap("filter.all")


def test_open_thread_by_tapping(paired):
    app = paired
    app.tap("inbox.row.mailbox")
    app.wait_screen("thread:mailbox")
    wait_for(lambda: app.thread("mailbox").get("loaded"), what="history")
    files = [f for m in app.messages("mailbox") for f in m["files"]]
    assert files and files[0]["name"] == "invoice-oct.pdf"
    wait_for(lambda: app.element(f"file.{files[0]['id']}"), what="file card")
    app.tap("thread.back")
    app.wait_screen("inbox")


def test_send_message_and_stream_reply(paired):
    app = paired
    app.tap("inbox.row.trader")
    app.wait_screen("thread:trader")
    wait_for(lambda: app.thread("trader").get("loaded"), what="history")
    before = app.messages("trader")[-1]["id"]
    app.post("/type", {"agent": "trader", "text": "hello trader"})
    app.tap("composer.send")
    reply = wait_for(lambda: last_agent_reply(app, "trader", after_id=before), what="reply")
    assert reply["text"] == "Got it: hello trader"
    assert app.thread("trader")["draft"] == ""
    texts = [m["text"] for m in app.messages("trader")]
    assert texts[-2:] == ["hello trader", "Got it: hello trader"]
    app.screenshot("04-thread")


def test_running_state_and_stop(paired, fake):
    app = paired
    app.post("/navigate", {"route": "thread", "agent": "research"})
    app.post("/send", {"agent": "research", "text": "hold on, keep reading"})
    wait_for(lambda: app.agent("research")["state"]["working"], what="research working")
    status = wait_for(lambda: app.element("thread.status"), what="status line")
    assert status["label"].startswith("Working")
    app.screenshot("05-thread-working")

    app.post("/navigate", {"route": "inbox"})
    app.tap("filter.running")
    wait_for(lambda: app.state()["inbox_rows"] == ["research"], what="running filter")
    app.screenshot("06-inbox-running")
    app.tap("filter.all")

    app.post("/stop", {"agent": "research"})
    wait_for(lambda: not app.agent("research")["state"]["working"], what="stopped")
    wait_for(lambda: app.agent("research")["last_message"]["text"] == "Stopped.", what="stopped notice")


def test_approval_buttons(paired, fake):
    app = paired
    app.tap("inbox.row.infra")
    app.wait_screen("thread:infra")
    wait_for(lambda: app.thread("infra").get("loaded"), what="history")
    card = next(m for m in reversed(app.messages("infra")) if m["actions"] == ["Approve", "Not now"])
    # Threads open at their unread boundary; this approval is at the latest end.
    if app.element("thread.latest"):
        app.tap("thread.latest")
    app.screenshot("07-thread-approval")

    app.tap(f"action.{card['id']}.Approve")
    wait_for(lambda: next(m for m in app.messages("infra") if m["id"] == card["id"]).get("answer") == "Approve", what="answered")
    reply = wait_for(lambda: last_agent_reply(app, "infra", after_id=card["id"]), what="reply to approve")
    assert reply["text"].startswith("Opened PR #482")
    assert "[Replying to your earlier message:]" in fake.prompts()[-1]["prompt"]
    wait_for(lambda: app.element(f"answer.{card['id']}"), what="answer chip")
    assert not app.agent("infra")["needs_you"]


def test_copy_blocks(paired):
    app = paired
    app.post("/navigate", {"route": "thread", "agent": "mailbox"})
    before = app.messages("mailbox")[-1]["id"]
    app.post("/send", {"agent": "mailbox", "text": "draft a reply to the vendor"})
    reply = wait_for(lambda: last_agent_reply(app, "mailbox", after_id=before), what="draft")
    block = f"{reply['id']}.1"  # segments: prose, subject, body, shell
    wait_for(lambda: app.element(f"copy.{block}"), what="copy button")
    app.screenshot("08-copy-blocks")

    app.tap(f"copy.{block}")
    wait_for(lambda: app.state().get("copied_block") == block, what="copied state")
    assert app.state()["toast"] == "Subject copied"
    assert app.get("/clipboard").json()["text"] == "Moving our call to Thursday"
    app.screenshot("09-copied")

    app.tap(f"copy.{reply['id']}.3")
    wait_for(lambda: app.get("/clipboard").json()["text"].startswith("aws sqs get-queue-attributes"), what="shell copied")
    assert app.state()["toast"] == "Command copied"


def test_attachments(paired, fake):
    app = paired
    app.post("/navigate", {"route": "thread", "agent": "builder"})
    app.tap("composer.attach")
    app.wait_screen("attach")
    app.post("/attach/add", {"name": "notes.txt", "mime": "text/plain", "base64": base64.b64encode(b"build notes").decode()})
    png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
    app.post("/attach/add", {"name": "screen.png", "mime": "image/png", "base64": base64.b64encode(png).decode()})
    wait_for(lambda: app.state()["attach"]["pending"] and all(p.get("file") for p in app.state()["attach"]["pending"]), what="uploads")
    count = wait_for(lambda: app.element("attach.count"), what="tray")
    assert count["label"] == "Ready to send · 2"
    app.post("/attach/note", {"text": "for the release"})
    app.screenshot("10-attach")

    app.tap("attach.send")
    app.wait_screen("thread:builder")
    sent = wait_for(lambda: next((m for m in app.messages("builder") if m["role"] == "user" and m["files"]), None), what="sent files")
    assert [f["name"] for f in sent["files"]] == ["notes.txt", "screen.png"]
    assert sent["text"] == "for the release"
    reply = wait_for(lambda: last_agent_reply(app, "builder", after_id=sent["id"]), what="reply")
    assert reply["text"] == "Got notes.txt, screen.png."
    app.screenshot("11-thread-files")


def test_pasted_images_appear_inline_above_composer(paired, fake):
    app = paired
    app.post("/navigate", {"route": "thread", "agent": "builder"})
    app.wait_screen("thread:builder")
    app.post("/type", {"agent": "builder", "text": "Look at this screenshot"})

    # Two distinct valid PNG images (blue and coral 1x1 pixels) so thumbnails render inline.
    blue_png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
    coral_png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
    app.post("/composer/paste", {"agent": "builder", "name": "first.png", "mime": "image/png", "base64": base64.b64encode(blue_png).decode()})
    app.post("/composer/paste", {"agent": "builder", "name": "second.png", "mime": "image/png", "base64": base64.b64encode(coral_png).decode()})

    # Pasting stays in the thread instead of opening the modal attach sheet.
    assert app.state()["screen"] == "thread:builder"
    assert not app.state()["attach"]["presented"]

    attachments = wait_for(
        lambda: (items := app.thread("builder").get("draft_attachments") or [])
        and len(items) == 2
        and all(p.get("file") for p in items)
        and items,
        what="inline pasted image uploads",
    )
    first_id, second_id = attachments[0]["id"], attachments[1]["id"]
    strip = wait_for(lambda: app.element("composer.attachments"), what="inline attachment strip")
    first_tile = wait_for(lambda: app.element(f"composer.attachment.{first_id}"), what="first thumbnail")
    second_tile = wait_for(lambda: app.element(f"composer.attachment.{second_id}"), what="second thumbnail")
    text_box = wait_for(lambda: app.element("composer.text"), what="composer text box")

    # Pasted image strip and thumbnails appear inline above the input text box.
    assert strip["frame"][1] + strip["frame"][3] <= text_box["frame"][1] + 2
    assert first_tile["frame"][1] + first_tile["frame"][3] <= text_box["frame"][1] + 2
    assert second_tile["frame"][1] + second_tile["frame"][3] <= text_box["frame"][1] + 2
    app.screenshot("11b-composer-pasted-images")

    # Removing one thumbnail keeps the other image and preserves the draft text.
    app.tap(f"composer.attachment.remove.{first_id}")
    wait_for(lambda: [p["id"] for p in app.thread("builder").get("draft_attachments") or []] == [second_id], what="removed first image")
    assert app.thread("builder")["draft"] == "Look at this screenshot"

    before_id = app.messages("builder")[-1]["id"] if app.messages("builder") else 0
    app.tap("composer.send")
    sent = wait_for(
        lambda: next((m for m in app.messages("builder") if m["id"] > before_id and m["role"] == "user"), None),
        what="sent inline image with draft text",
    )
    assert sent["text"] == "Look at this screenshot"
    assert [f["name"] for f in sent["files"]] == ["second.png"]
    wait_for(lambda: not (app.thread("builder").get("draft_attachments") or []), what="inline attachments cleared")
    assert app.thread("builder")["draft"] == ""
    wait_for(lambda: app.element("composer.attachments") is None, what="inline strip hidden after send")

    # An inline pasted image can also be sent without any accompanying text.
    before_solo = sent["id"]
    app.post("/composer/paste", {"agent": "builder", "name": "solo.png", "mime": "image/png", "base64": base64.b64encode(coral_png).decode()})
    wait_for(
        lambda: (items := app.thread("builder").get("draft_attachments") or [])
        and len(items) == 1
        and items[0].get("file"),
        what="solo image upload",
    )
    app.tap("composer.send")
    solo = wait_for(
        lambda: next((m for m in app.messages("builder") if m["id"] > before_solo and m["role"] == "user"), None),
        what="sent image-only message",
    )
    assert solo["text"] == ""
    assert [f["name"] for f in solo["files"]] == ["solo.png"]
    wait_for(lambda: not (app.thread("builder").get("draft_attachments") or []), what="solo inline attachment cleared")


def test_drive_mode(paired, fake):
    app = paired
    app.post("/navigate", {"route": "thread", "agent": "infra"})
    app.tap("thread.audio")
    app.wait_screen("drive")
    d = app.state()["drive"]
    assert d["agent"] == "infra" and d["phase"] == "listening" and d["short_answers"]
    app.screenshot("12-drive-listening")

    app.post("/drive/say", {"text": "did the fix", "final": False})
    wait_for(lambda: app.state()["drive"]["heard"] == "did the fix", what="live transcript")
    app.post("/drive/say", {"text": "Did the fix ship?"})
    wait_for(lambda: app.state()["drive"]["last_question"] == "Did the fix ship?", what="question")
    answer = wait_for(lambda: app.state()["drive"]["last_answer"], timeout=15, what="spoken answer")
    assert answer == "Yes, it's live. The alarm is set. Nothing needs you right now."
    s = app.state()
    assert s["drive"]["details_saved"], "the part after --- stays in the thread"
    assert answer in s["speech"]["spoken"]
    assert fake.prompts()[-1]["prompt"].startswith("[The user is driving")
    wait_for(lambda: next(a for a in app.state()["agents"] if a["name"] == "infra").get("unread_count") == 0,
             what="a reply heard in drive mode counts as read")
    app.screenshot("13-drive-answer")
    app.tap("drive.transcript")
    wait_for(lambda: app.element("drive.transcript.answer"), what="full reply sheet")
    assert answer in app.element("drive.transcript.answer")["label"]
    app.screenshot("13-drive-conversation")
    app.tap("drive.transcript.done")
    wait_for(lambda: not app.state()["drive"]["transcript_presented"], what="reply sheet dismissed")
    wait_for(lambda: app.state()["drive"]["phase"] == "listening", what="back to listening")

    app.tap("drive.mute")
    wait_for(lambda: app.state()["drive"]["muted"], what="muted")
    assert not app.state()["speech"]["listening"]
    app.post("/drive/say", {"text": "ignored while muted"})
    time.sleep(0.5)
    assert app.state()["drive"]["last_question"] == "Did the fix ship?"
    app.tap("drive.exit")
    app.wait_screen("thread:infra")


def test_drive_pause_only_pauses_the_mic(paired, fake):
    """Pause is for the user's side: an answer already on its way is still spoken."""
    app = paired
    app.post("/drive/start", {"agent": "infra"})
    app.wait_screen("drive")
    app.post("/drive/say", {"text": "Did the fix ship?"})
    wait_for(lambda: app.state()["drive"]["last_question"] == "Did the fix ship?", what="question")
    app.tap("drive.mute")
    wait_for(lambda: app.state()["drive"]["muted"], what="paused")
    assert not app.state()["speech"]["listening"]
    answer = wait_for(lambda: app.state()["drive"]["last_answer"], timeout=15, what="answer while paused")
    assert answer in app.state()["speech"]["spoken"]
    wait_for(lambda: app.state()["drive"]["phase"] == "listening", what="answer finished")
    assert app.element("drive.phase")["label"] == "PAUSED"
    app.screenshot("13b-drive-paused")
    app.tap("drive.mute")
    wait_for(lambda: app.state()["speech"]["listening"], what="resumed")
    app.tap("drive.exit")


def test_jobs_and_ask_about_a_run(paired, fake):
    app = paired
    runs_before = next(j for j in app.state()["jobs"] if j["name"] == "nightly-log-check")["runs"]
    fake.post("/admin/run", {"agent": "infra", "prompt": "check the logs", "job": "nightly-log-check"})
    wait_for(lambda: next(j for j in app.state()["jobs"] if j["name"] == "nightly-log-check")["runs"] == runs_before + 1,
             what="new run pushed over the websocket")

    app.post("/navigate", {"route": "job", "job": "nightly-log-check"})
    app.wait_screen("job:nightly-log-check")
    runs = app.state()["job_runs"]["nightly-log-check"]
    latest = runs[0]
    wait_for(lambda: app.element(f"job.ask.{latest['id']}"), what="ask button")
    app.screenshot("14-job")

    app.tap(f"job.ask.{latest['id']}")
    app.wait_screen("thread:infra")
    assert app.thread("infra")["reply_to"] == latest["id"]
    wait_for(lambda: app.element("thread.replyBar"), what="reply bar")
    app.post("/send", {"agent": "infra", "text": "why?"})
    wait_for(lambda: "[Replying to your earlier message:]" in fake.prompts()[-1]["prompt"], what="reply context")
    assert app.thread("infra").get("reply_to") is None


def test_swipe_to_reply_quotes_the_selected_message(paired, fake):
    app = paired
    fake.post("/admin/post", {"agent": "builder", "text": "The deployment finished successfully."})
    app.post("/navigate", {"route": "thread", "agent": "builder"})
    app.wait_screen("thread:builder")
    message = wait_for(lambda: next((m for m in app.messages("builder")
                                    if m["text"] == "The deployment finished successfully."), None),
                       what="message to reply to")
    row = f"message.{message['id']}"
    wait_for(lambda: app.element(row), what="message row")
    app.post("/swipe", {"id": row, "dx": -30, "dy": -150})
    assert app.thread("builder").get("reply_to") is None
    app.post("/swipe", {"id": row, "dx": -80, "dy": 4})
    wait_for(lambda: app.thread("builder").get("reply_to") == message["id"], what="selected reply")
    wait_for(lambda: app.element("thread.replyBar"), what="quoted composer preview")
    app.screenshot("reply-preview")
    app.tap("thread.cancelReply")
    assert app.thread("builder").get("reply_to") is None
    app.post("/swipe", {"id": row, "dx": -80, "dy": 0})
    app.post("/send", {"agent": "builder", "text": "What changed?"})
    wait_for(lambda: any(f'id={message["id"]}]' in p["prompt"] and "What changed?" in p["prompt"]
                        for p in fake.prompts()), what="exact reply reference delivered to bot")
    assert app.thread("builder").get("reply_to") is None
    sent = next(m for m in app.messages("builder") if m["role"] == "user" and m["text"] == "What changed?")
    assert sent["reply_to"] == message["id"]
    app.screenshot("reply-sent")


def test_server_pushes_reach_the_inbox(paired, fake):
    app = paired
    fake.post("/admin/post", {"agent": "builder", "text": "Deploy finished."})
    wait_for(lambda: app.agent("builder")["last_message"]["text"] == "Deploy finished.", timeout=5, what="pushed message")


def test_reconnects_after_server_restart(paired, fake):
    app = paired
    fake.stop()
    wait_for(lambda: app.state()["connection"] == "disconnected", timeout=10, what="disconnect noticed")
    fake.start()
    wait_for(lambda: app.state()["connection"] == "connected", timeout=40, what="reconnected")
    fake.post("/admin/post", {"agent": "trader", "text": "Back online."})
    wait_for(lambda: app.agent("trader")["last_message"]["text"] == "Back online.", timeout=5, what="message after reconnect")


SAMPLE = "Hello. This is how your agent replies will sound."


def test_voice_settings_navigation(paired):
    app = paired
    app.tap("inbox.settings")
    app.wait_screen("settings")
    app.screenshot("settings")
    app.tap("settings.voice")
    app.wait_screen("settings:voice")
    wait_for(lambda: app.element("voice.preview"), what="voice sample button")
    assert "voice.option.default" in app.ids()
    assert "voice.speed" in app.ids()
    app.screenshot("settings-voice")
    before = len(app.state()["speech"]["spoken"])
    app.tap("voice.preview")
    wait_for(lambda: app.state()["speech"]["spoken"][before:] == [SAMPLE], what="sample spoken")
    app.tap("voice.stop")
    wait_for(lambda: not app.state()["speech"]["speaking"], what="sample stopped")
    app.post("/navigate", {"route": "inbox"})
    app.wait_screen("inbox")


def test_choosing_a_voice_plays_it_and_replies_use_it(paired):
    app = paired
    app.post("/navigate", {"route": "inbox"})
    app.tap("inbox.settings")
    app.tap("settings.voice")
    app.wait_screen("settings:voice")
    wait_for(lambda: app.element("voice.option.fake.voice.ava"), what="voice list")
    # Downloaded high-quality voices are listed first.
    options = [i for i in app.ids() if i.startswith("voice.option.")]
    assert options[:3] == ["voice.option.default", "voice.option.fake.voice.ava", "voice.option.fake.voice.fred"]

    before = len(app.state()["speech"]["spoken"])
    app.tap("voice.option.fake.voice.ava")
    s = wait_for(lambda: (st := app.state())["speech"]["spoken"][before:] == [SAMPLE] and st, what="sample on choose")
    assert s["speech"]["voices_used"][-1] == "fake.voice.ava"
    assert s["speech_preferences"]["voice_id"] == "fake.voice.ava"
    app.screenshot("settings-voice-chosen")

    before = len(s["speech"]["spoken"])
    app.tap("voice.option.default")
    wait_for(lambda: app.state()["speech"]["voices_used"][before:] == [""], what="sample in the default voice")
    app.post("/navigate", {"route": "inbox"})
    app.wait_screen("inbox")


def test_drive_full_answers_still_delegate(paired, fake):
    app = paired
    app.post("/drive/start", {"agent": "infra"})
    app.wait_screen("drive")
    if app.state()["drive"]["short_answers"]:
        app.tap("drive.short")
    app.post("/drive/say", {"text": "Check the alert"})
    wait_for(lambda: app.state()["drive"]["last_answer"], timeout=15, what="full-answer reply")
    prompt = fake.prompts()[-1]["prompt"]
    assert "Drive mode: keep this conversation responsive" in prompt
    assert "unique nonempty session" in prompt
    assert not prompt.startswith("[The user is driving"), "full answers aren't asked to be short"
    app.tap("drive.short")
    app.tap("drive.exit")


def test_drive_reads_out_background_results_after_the_answer(paired, fake):
    """Background work finishing mid-question isn't taken as the answer; it's
    read out once the answer has been spoken."""
    app = paired
    app.post("/drive/start", {"agent": "infra"})
    app.wait_screen("drive")
    if app.state()["drive"]["short_answers"]:
        app.tap("drive.short")  # full answers: the fake agent can hold
    app.post("/drive/say", {"text": "Please hold"})
    wait_for(lambda: app.state()["drive"]["phase"] == "thinking", what="waiting for the answer")

    result = "The alert was a false positive."
    fake.post("/admin/post", {"agent": "infra", "job": "background",
                              "text": result + "\n---\nThe disk alarm fired on a stale metric."})
    time.sleep(1)
    s = app.state()
    assert s["drive"].get("last_answer") is None, "a background result is not the answer"
    assert result not in s["speech"]["spoken"], "nothing talks over the pending answer"

    fake.post("/admin/release")
    wait_for(lambda: app.state()["drive"]["last_answer"] == "Done holding.", timeout=15, what="the real answer")
    spoken = wait_for(lambda: (sp := app.state()["speech"]["spoken"]) and result in sp and sp, timeout=10,
                      what="background result read out")
    assert spoken.index(result) > spoken.index("Done holding.")
    wait_for(lambda: next(a for a in app.state()["agents"] if a["name"] == "infra").get("unread_count") == 0,
             what="background result read aloud counts as read")
    wait_for(lambda: app.state()["drive"]["phase"] == "listening", what="back to listening")
    app.tap("drive.short")
    app.tap("drive.exit")


def test_open_items_keeps_background_runs_accessible(paired):
    app = paired
    app.tap("filter.needsYou")
    wait_for(lambda: app.element("items.add"), what="open items list")
    app.tap("items.add")
    wait_for(lambda: app.element("items.cancel"), what="new item editor")
    app.screenshot("open-item-editor")
    app.tap("items.cancel")
    app.tap("items.runs")
    wait_for(lambda: app.element("tasks.empty"), what="empty active tasks")
    assert "tasks.archived" in app.ids()
    app.screenshot("open-items-background-runs")
    app.tap("filter.all")
    wait_for(lambda: app.element("inbox.row.infra"), what="ordinary inbox restored")


def test_unread_badge_and_last_read_divider(paired, fake):
    app = paired
    # A fresh conversation gets an incoming message while the inbox is visible.
    fake.post("/admin/post", {"agent": "builder", "text": "Unread reporting check"})
    wait_for(lambda: next((a for a in app.state()["agents"] if a["name"] == "builder"), {}).get("unread_count", 0) > 0,
             what="unread inbox count")
    app.tap("inbox.row.builder")
    app.wait_screen("thread:builder")
    wait_for(lambda: app.element("thread.unreadDivider"), what="new messages divider")
    if app.element("thread.latest"):
        app.tap("thread.latest")
    wait_for(lambda: next(a for a in app.state()["agents"] if a["name"] == "builder").get("unread_count") == 0,
             what="visible thread marked read")
    app.screenshot("unread-divider")
    app.tap("thread.back")


def test_focusing_or_resting_at_the_bottom_marks_a_thread_read(paired, fake):
    """Opening a long thread at its divider leaves it unread. Focusing the
    message box reads it; scrolling only reads it once the bottom has stayed
    within the bottom buffer for 1 second."""
    app = paired
    agent = "mailbox"
    app.post("/navigate", {"route": "inbox"})

    def unread():
        return next(a for a in app.state()["agents"] if a["name"] == agent).get("unread_count", 0)

    def open_long_unread_thread(tag):
        before = unread()
        for i in range(25):  # tall enough that the bottom is off screen
            fake.post("/admin/post", {"agent": agent, "text": f"{tag} report {i}\n" + "detail line\n" * 4})
        wait_for(lambda: unread() >= before + 25, what=f"{tag} reports unread")
        app.tap(f"inbox.row.{agent}")
        app.wait_screen(f"thread:{agent}")
        wait_for(lambda: app.element("thread.unreadDivider"), what="new messages divider")
        count = unread()
        time.sleep(1.5)
        assert unread() == count > 0, "opening at the divider with the bottom off screen doesn't mark read"

    open_long_unread_thread("focus")
    app.tap("composer.text")
    wait_for(lambda: unread() == 0, what="focusing the message box marks the thread read")
    app.screenshot("unread-focus")
    app.tap("thread.back")
    app.wait_screen("inbox")

    open_long_unread_thread("scroll")
    app.post("/scroll", {"id": "thread.messages", "to": "top"})
    time.sleep(1.5)
    assert unread() > 0, "scrolling away from the bottom doesn't mark read"

    # Jump to latest lands at the bottom and hides itself.
    wait_for(lambda: app.element("thread.latest"), what="jump to latest shown away from the bottom")
    app.tap("thread.latest")
    wait_for(lambda: not app.element("thread.latest"), what="jump to latest hidden at the bottom")
    time.sleep(0.5)
    assert unread() > 0, "a brief stop at the bottom doesn't mark read"
    wait_for(lambda: unread() == 0, what="1 second at the bottom marks the thread read")
    app.screenshot("unread-bottom-dwell")
    app.tap("thread.back")
    app.wait_screen("inbox")


def test_background_runs_appear_in_running_tab(paired, fake):
    app = paired
    app.post("/navigate", {"route": "inbox"})
    app.tap("filter.running")
    fake.post("/admin/background", {
        "agent": "builder",
        "prompt": "hold for code review",
        "kind": "ask",
        "label": "code-review",
    })
    run_id = wait_for(lambda: (app.state().get("background_runs") or [None])[0], what="background run pushed")
    wait_for(lambda: app.element(f"running.row.{run_id}"), what="background run row")
    app.screenshot("running-background")
    fake.post("/admin/release", {})
    wait_for(lambda: not app.state().get("background_runs"), what="background run cleared")
    app.tap("filter.all")


def test_drive_agent_selector_shows_unreads_and_switches(paired, fake):
    app = paired

    def unread_of(name):
        return app.agent(name).get("unread_count", 0)

    def other_unread(current):
        return sum(a.get("unread_count", 0) for a in app.state()["agents"] if a["name"] != current)

    def badge_text(count):
        return "99+" if count > 99 else str(count)

    app.post("/drive/start", {"agent": "infra"})
    app.wait_screen("drive")

    builder_before = unread_of("builder")
    other_before = other_unread("infra")
    fake.post("/admin/post", {"agent": "builder", "text": "Build finished cleanly."})
    fake.post("/admin/post", {"agent": "builder", "text": "Ready for release."})

    expected_builder = builder_before + 2
    expected_other = other_before + 2
    wait_for(lambda: unread_of("builder") == expected_builder, what="builder unread count")
    header_badge = wait_for(
        lambda: (e := app.element("drive.agent.unread")) and e.get("label") == badge_text(expected_other) and e,
        what="other-agent unread badge on drive selector pill",
    )
    assert header_badge["label"] == badge_text(expected_other)
    app.screenshot("13c-drive-selector-badge")

    app.tap("drive.agent")
    wait_for(lambda: app.state()["drive"].get("agent_picker_presented"), what="drive agent picker sheet")
    builder_option = wait_for(lambda: app.element("drive.agent.option.builder"), what="builder option")
    builder_badge = wait_for(lambda: app.element("drive.agent.unread.builder"), what="builder unread badge")
    assert builder_badge["label"] == badge_text(expected_builder)

    # Unread agents appear above read agents in the picker.
    read_names = {a["name"] for a in app.state()["agents"] if a.get("unread_count", 0) == 0}
    if read_names:
        read_option = wait_for(
            lambda: next(
                (e for e in app.tree()["elements"]
                 if e.get("id", "").startswith("drive.agent.option.")
                 and e["id"].removeprefix("drive.agent.option.") in read_names),
                None,
            ),
            what="visible read agent option",
        )
        assert builder_option["frame"][1] < read_option["frame"][1], "unread agents should appear above read agents"
    app.screenshot("13d-drive-agent-picker")

    app.tap("drive.agent.option.builder")
    wait_for(lambda: app.state()["drive"]["agent"] == "builder", what="switched drive agent to builder")
    wait_for(lambda: not app.state()["drive"].get("agent_picker_presented"), what="picker dismissed after switch")

    remaining_other = other_unread("builder")
    if remaining_other > 0:
        wait_for(
            lambda: (e := app.element("drive.agent.unread")) and e.get("label") == badge_text(remaining_other),
            what="header badge updated after switching to builder",
        )
    else:
        wait_for(lambda: app.element("drive.agent.unread") is None, what="header badge hidden when no other unreads")

    app.tap("drive.exit")
    app.wait_screen("inbox")


def test_nested_agent_tree_collapse_rollup_and_ignore(paired, fake):
    app = paired

    def unread_of(name):
        return app.agent(name).get("unread_count", 0)

    def badge_text(count):
        return "99+" if count > 99 else str(count)

    try:
        fake.post("/admin/parent", {"agent": "builder", "parent": "infra"})
        fake.post("/admin/parent", {"agent": "research", "parent": "infra"})
        fake.post("/admin/post", {"agent": "builder", "text": "Release artifacts ready."})
        fake.post("/admin/post", {"agent": "research", "text": "Competitor note updated."})
        app.post("/refresh")

        # Parents start collapsed: nested reports are hidden and unreads roll up onto the parent.
        wait_for(lambda: app.element("inbox.toggle.infra"), what="parent disclosure toggle")
        wait_for(
            lambda: unread_of("builder") > 0 and unread_of("research") > 0,
            what="report unread counts refreshed",
        )
        assert app.element("inbox.row.builder") is None, "nested reports start collapsed"
        assert app.element("inbox.row.research") is None

        def rollup_matches(agents):
            total = sum(unread_of(name) for name in agents)
            e = app.element("inbox.unread.infra")
            return total > 0 and e is not None and e.get("label") == badge_text(total)

        wait_for(
            lambda: rollup_matches(("infra", "builder", "research")),
            what="rolled-up unread count on collapsed parent",
        )
        app.screenshot("15-inbox-tree-collapsed")

        # Expanding shows reports indented under the parent, with per-agent unread counts.
        app.tap("inbox.toggle.infra")
        infra_row = wait_for(lambda: app.element("inbox.row.infra"), what="parent row")
        builder_row = wait_for(lambda: app.element("inbox.row.builder"), what="expanded builder row")
        wait_for(lambda: app.element("inbox.row.research"), what="expanded research row")
        assert builder_row["frame"][0] > infra_row["frame"][0], "reports should be indented under parent"
        app.screenshot("16-inbox-tree-expanded")

        # Toggling ignore on builder marks it ignored and excludes it from parent rollup when collapsed.
        app.tap("inbox.ignore.builder")
        wait_for(lambda: app.agent("builder").get("parent_ignored") is True, what="builder marked ignored")
        wait_for(lambda: app.element("inbox.ignored.builder"), what="ignored chip shown")

        app.tap("inbox.toggle.infra")
        wait_for(lambda: app.element("inbox.row.builder") is None, what="reports collapsed again")
        wait_for(
            lambda: rollup_matches(("infra", "research")),
            what="ignored report excluded from collapsed parent rollup",
        )
    finally:
        fake.post("/admin/parent", {"agent": "builder", "parent": ""})
        fake.post("/admin/parent", {"agent": "research", "parent": ""})
        app.post("/refresh")


def test_notification_then_back_with_keyboard_open_preserves_scroll_position(paired, fake):
    app = paired
    for i in range(25):
        fake.post("/admin/post", {"agent": "mailbox", "text": f"Scroll check {i}\n" + "line\n" * 3})
        fake.post("/admin/post", {"agent": "builder", "text": f"Alert check {i}\n" + "line\n" * 3})

    app.tap("inbox.row.mailbox")
    app.wait_screen("thread:mailbox")
    wait_for(lambda: app.thread("mailbox").get("loaded"), what="mailbox loaded")
    newest_msg = wait_for(
        lambda: next((m for m in reversed(app.messages("mailbox")) if m["text"].startswith("Scroll check 24")), None),
        what="latest mailbox scroll message",
    )
    if app.element("thread.latest"):
        app.tap("thread.latest")
        wait_for(lambda: app.element("thread.latest") is None, what="jumped to latest")

    composer_closed = wait_for(lambda: app.element("composer.text"), what="mailbox composer")
    closed_y = composer_closed["frame"][1]

    # Open the keyboard in mailbox before tapping a notification for another thread.
    app.tap("composer.text")
    wait_for(lambda: app.state().get("composer_focused") is True, what="mailbox composer focused")
    wait_for(lambda: app.element("thread.latest") is None, what="stayed at bottom with keyboard open")
    time.sleep(0.5)
    open_y = app.element("composer.text")["frame"][1]
    software_keyboard_shown = open_y < closed_y - 50

    # Tap a notification for builder, pushing it on top of mailbox, then go back.
    app.post("/notification", {"target": "builder"})
    app.wait_screen("thread:builder")
    wait_for(lambda: app.thread("builder").get("loaded"), what="builder loaded")
    app.tap("thread.back")
    app.wait_screen("thread:mailbox")

    # Returning to mailbox dismisses the keyboard cleanly, keeps the bottom
    # scroll position (no Jump to latest drift), and leaves the composer ready
    # to lift above the keyboard if focused again.
    wait_for(lambda: app.state().get("composer_focused") is False, what="composer unfocused after back")
    wait_for(
        lambda: (el := app.element("composer.text")) and abs(el["frame"][1] - closed_y) <= 4,
        what="composer returns to bottom",
    )
    time.sleep(0.5)
    assert app.state().get("composer_focused") is False
    assert app.element("thread.latest") is None, "returning from notification should keep bottom scroll position"
    newest = wait_for(lambda: app.element(f"message.{newest_msg['id']}"), what="newest message visible")
    composer_after = app.element("composer.text")
    assert newest["frame"][1] + newest["frame"][3] <= composer_after["frame"][1] + 4
    app.screenshot("17-notification-back-scroll")

    # Focusing the composer again must lift cleanly above the keyboard (not stay buried).
    app.tap("composer.text")
    wait_for(lambda: app.state().get("composer_focused") is True, what="composer refocused")
    if software_keyboard_shown:
        wait_for(
            lambda: (el := app.element("composer.text")) and abs(el["frame"][1] - open_y) <= 8,
            what="composer lifts cleanly on refocus",
        )
    assert app.element("thread.latest") is None
    app.tap("thread.back")
    app.wait_screen("inbox")
