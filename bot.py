#!/usr/bin/env python3
"""Discord temporary email bot, powered by Guerrilla Mail, with mail.tm as backup."""

import asyncio
import html
import io
import json
import logging
import os
import secrets
from html.parser import HTMLParser
from pathlib import Path

import aiohttp
import discord
from discord import app_commands
from discord.ext import tasks

# Guerrilla Mail is tried first; mail.tm is the backup
GUERRILLA = "https://api.guerrillamail.com/ajax.php"
MAILTM = "https://api.mail.tm"
FIRST_NAMES = ("alex", "sam", "rahim", "karim", "nadia", "sara", "tanvir", "mitu",
               "john", "emma", "arif", "rafi", "lina", "omar", "maya", "nabil")
LAST_NAMES = ("ahmed", "khan", "hasan", "islam", "smith", "brown", "roy", "das",
              "miller", "rahman", "sarkar", "wilson", "akter", "chowdhury")
TOKEN = os.environ.get("DISCORD_TOKEN", "")
OWNER_ID = int(os.environ.get("OWNER_ID", "0"))
DATA_FILE = Path(os.environ.get("DATA_FILE", "data/data.json"))
POLL_SECONDS = 20

logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
log = logging.getLogger("tempmail")


class MailError(Exception):
    pass


class HTMLText(HTMLParser):
    """Turn an HTML email into plain text while keeping links."""

    def __init__(self):
        super().__init__()
        self.parts, self.skip, self.href = [], 0, None

    def handle_starttag(self, tag, attrs):
        if tag in ("script", "style"):
            self.skip += 1
        elif tag == "a":
            self.href = dict(attrs).get("href")
        elif tag in ("br", "p", "div", "tr", "li"):
            self.parts.append("\n")

    def handle_endtag(self, tag):
        if tag in ("script", "style"):
            self.skip = max(0, self.skip - 1)
        elif tag == "a" and self.href:
            self.parts.append(f" <{self.href}> ")
            self.href = None

    def handle_data(self, data):
        if not self.skip:
            self.parts.append(data)


def body_of(message):
    text = (message.get("text") or "").strip()
    if text:
        return text
    parser = HTMLText()
    parser.feed("".join(message.get("html") or []))
    lines = (line.strip() for line in "".join(parser.parts).splitlines())
    return "\n".join(line for line in lines if line) or "(empty message)"


def members(payload):
    """Accept a plain list, "hydra:member" or "member" collections."""
    if isinstance(payload, list):
        return payload
    payload = payload or {}
    return payload.get("hydra:member") or payload.get("member") or []


def random_name():
    """A name-like mailbox, for example rahim.ahmed4821."""
    return (f"{secrets.choice(FIRST_NAMES)}.{secrets.choice(LAST_NAMES)}"
            f"{secrets.randbelow(9000) + 1000}")


class TempMailBot(discord.Client):
    def __init__(self):
        super().__init__(intents=discord.Intents.default(),
                         allowed_mentions=discord.AllowedMentions.none())
        self.tree = app_commands.CommandTree(self)
        self.http_session = None
        self.boxes = {}

    def load(self):
        if DATA_FILE.exists():
            try:
                self.boxes = json.loads(DATA_FILE.read_text())
            except json.JSONDecodeError:
                log.error("Data file is damaged, starting empty")

    def save(self):
        DATA_FILE.parent.mkdir(parents=True, exist_ok=True)
        temp = DATA_FILE.with_suffix(".tmp")
        temp.write_text(json.dumps(self.boxes))
        temp.chmod(0o600)
        temp.replace(DATA_FILE)

    async def setup_hook(self):
        self.load()
        self.http_session = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=20))
        await self.tree.sync()
        self.poll_mail.start()

    async def close(self):
        self.poll_mail.cancel()
        if self.http_session:
            await self.http_session.close()
        await super().close()

    async def on_ready(self):
        log.info("ONLINE as %s", self.user)

    # ---------- mail.tm ----------

    async def api(self, base, method, path, token=None, **kwargs):
        headers = {"Accept": "application/ld+json"}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        try:
            async with self.http_session.request(method, base + path, headers=headers, **kwargs) as resp:
                if resp.status == 204:
                    return 204, None
                return resp.status, await resp.json(content_type=None)
        except (aiohttp.ClientError, asyncio.TimeoutError, json.JSONDecodeError) as error:
            raise MailError(f"Mail server unreachable ({type(error).__name__})") from error

    async def box_api(self, box, method, path):
        """Call the API for one mailbox, renewing the token if it expired."""
        base = box.get("api", MAILTM)
        status, data = await self.api(base, method, path, box.get("token"))
        if status == 401:
            status, auth = await self.api(base, "POST", "/token", json={
                "address": box["address"], "password": box["password"]})
            if status != 200:
                raise MailError("This mailbox has expired. Use /new")
            box["token"] = auth["token"]
            self.save()
            status, data = await self.api(base, method, path, box["token"])
        if status >= 400:
            raise MailError(f"Mail server error (HTTP {status})")
        return data

    async def create_box(self):
        errors = []
        for name, create in (("Guerrilla Mail", self.create_guerrilla),
                             ("mail.tm", self.create_mailtm)):
            try:
                return await create()
            except MailError as error:
                log.error("%s failed: %s", name, error)
                errors.append(f"{name}: {error}")
        raise MailError("Could not create an email.\n" + "\n".join(errors))

    # ---------- Guerrilla Mail ----------

    async def guerrilla(self, function, sid=None, **params):
        params.update(f=function, ip="127.0.0.1", agent="TempMailBot")
        if sid:
            params["sid_token"] = sid
        try:
            async with self.http_session.get(GUERRILLA, params=params) as resp:
                if resp.status != 200:
                    raise MailError(f"refused the request (HTTP {resp.status})")
                return await resp.json(content_type=None)
        except (aiohttp.ClientError, asyncio.TimeoutError, json.JSONDecodeError) as error:
            raise MailError(f"Mail server unreachable ({type(error).__name__})") from error

    async def create_guerrilla(self):
        session = await self.guerrilla("get_email_address")
        sid = (session or {}).get("sid_token")
        if not sid:
            raise MailError("no session returned")
        # A long random part, because anyone who knows a name can open its inbox
        data = await self.guerrilla("set_email_user", sid,
                                    email_user=random_name() + secrets.token_hex(3))
        if not (data or {}).get("email_addr"):
            raise MailError("no address returned")
        box = {"api": GUERRILLA, "address": data["email_addr"],
               "token": data.get("sid_token", sid), "seen": []}
        # Skip the welcome message the service puts in new inboxes
        box["seen"] = [m["id"] for m in await self.list_messages(box)]
        return box

    async def list_messages(self, box):
        if box.get("api") != GUERRILLA:
            return members(await self.box_api(box, "GET", "/messages"))
        data = await self.guerrilla("check_email", box["token"], seq=0)
        if (data or {}).get("email") not in (None, box["address"]):
            # The session expired: reopen the same address
            restored = await self.guerrilla("set_email_user", box["token"],
                                            email_user=box["address"].split("@")[0])
            box["token"] = restored.get("sid_token", box["token"])
            self.save()
            data = await self.guerrilla("check_email", box["token"], seq=0)
        return [{"id": str(m["mail_id"]),
                 "subject": html.unescape(m.get("mail_subject") or ""),
                 "from": {"address": m.get("mail_from") or "unknown"}}
                for m in (data or {}).get("list", [])]

    async def get_message(self, box, message_id):
        if box.get("api") != GUERRILLA:
            return await self.box_api(box, "GET", f"/messages/{message_id}")
        data = await self.guerrilla("fetch_email", box["token"], email_id=message_id)
        if not data:
            raise MailError("That message is no longer available")
        return {"subject": html.unescape(data.get("mail_subject") or ""),
                "from": {"address": data.get("mail_from") or "unknown"},
                "html": [data.get("mail_body") or ""]}

    async def delete_box(self, box):
        if box.get("api") == GUERRILLA:
            await self.guerrilla("forget_me", box["token"], email_addr=box["address"])
        else:
            await self.box_api(box, "DELETE", f"/accounts/{box['id']}")

    # ---------- mail.tm ----------

    async def create_mailtm(self, base=MAILTM):
        status, data = await self.api(base, "GET", "/domains")
        if status != 200:
            raise MailError(f"refused the request (HTTP {status})")
        domains = [d["domain"] for d in members(data)
                   if d.get("isActive", True) and not d.get("isPrivate", False)]
        if not domains:
            log.error("No usable domain in response: %.300s", data)
            raise MailError("no email domain available")
        address = f"{random_name()}@{domains[0]}"
        password = secrets.token_urlsafe(18)
        status, account = await self.api(base, "POST", "/accounts", json={
            "address": address, "password": password})
        if status != 201:
            raise MailError(f"could not create the mailbox (HTTP {status})")
        status, auth = await self.api(base, "POST", "/token", json={
            "address": address, "password": password})
        if status != 200:
            raise MailError(f"mailbox login failed (HTTP {status})")
        return {"api": base, "id": account["id"], "address": address,
                "password": password, "token": auth["token"], "seen": []}

    # ---------- background delivery ----------

    @tasks.loop(seconds=POLL_SECONDS)
    async def poll_mail(self):
        for user_id, box in list(self.boxes.items()):
            if self.boxes.get(user_id) is not box:
                continue
            try:
                messages = await self.list_messages(box)
                for item in reversed(messages):
                    if item["id"] in box["seen"]:
                        continue
                    full = await self.get_message(box, item["id"])
                    await self.deliver(int(user_id), full)
                    box["seen"] = (box["seen"] + [item["id"]])[-100:]
                    self.save()
            except MailError as error:
                log.warning("Mailbox check failed: %s", error)
            except Exception:
                log.exception("Unexpected error while checking a mailbox")
            await asyncio.sleep(0.5)  # stay well under the API rate limit

    @poll_mail.before_loop
    async def before_poll(self):
        await self.wait_until_ready()

    async def deliver(self, user_id, message):
        try:
            user = self.get_user(user_id) or await self.fetch_user(user_id)
            await user.send(**render(message))
        except (discord.Forbidden, discord.NotFound):
            log.info("Cannot DM a user; they can still use /inbox")


def render(message):
    body = body_of(message).replace("](", "] (")  # defuse masked links
    sender = (message.get("from") or {}).get("address", "unknown")
    embed = discord.Embed(title=(message.get("subject") or "(no subject)")[:256],
                          description=body[:3500], color=0x5865F2)
    embed.add_field(name="From", value=sender[:1024], inline=False)
    embed.set_footer(text="Powered by Guerrilla Mail / mail.tm")
    result = {"embed": embed}
    if len(body) > 3500:
        result["file"] = discord.File(io.BytesIO(body.encode()), filename="message.txt")
    return result


bot = TempMailBot()


def box_of(interaction):
    box = bot.boxes.get(str(interaction.user.id))
    if not box:
        raise MailError("You have no email yet. Use /new")
    return box


@bot.tree.command(name="new", description="Create a new temporary email")
@app_commands.checks.cooldown(1, 30)
async def new_email(interaction: discord.Interaction):
    await interaction.response.defer(ephemeral=True)
    old = bot.boxes.get(str(interaction.user.id))
    box = await bot.create_box()
    bot.boxes[str(interaction.user.id)] = box
    bot.save()
    if old:
        try:
            await bot.delete_box(old)
        except MailError:
            pass
    await interaction.followup.send(
        f"📧 Your temporary email:\n`{box['address']}`\n"
        "New mail will arrive in your DM. You can also use /inbox.", ephemeral=True)


@bot.tree.command(name="email", description="Show your current email")
async def show_email(interaction: discord.Interaction):
    await interaction.response.send_message(f"`{box_of(interaction)['address']}`", ephemeral=True)


@bot.tree.command(name="inbox", description="List received messages")
@app_commands.checks.cooldown(2, 10)
async def inbox(interaction: discord.Interaction):
    await interaction.response.defer(ephemeral=True)
    messages = await bot.list_messages(box_of(interaction))
    lines = [f"**{n}.** {discord.utils.escape_markdown((m.get('subject') or '(no subject)')[:80])}"
             f" — `{(m.get('from') or {}).get('address', 'unknown')[:60]}`"
             for n, m in enumerate(messages[:10], 1)]
    text = "\n".join(lines) + "\n\nUse /read <number>" if lines else "📭 Inbox is empty."
    await interaction.followup.send(text[:2000], ephemeral=True)


@bot.tree.command(name="read", description="Read one message")
@app_commands.describe(number="Message number from /inbox")
@app_commands.checks.cooldown(3, 10)
async def read(interaction: discord.Interaction, number: app_commands.Range[int, 1, 30]):
    await interaction.response.defer(ephemeral=True)
    box = box_of(interaction)
    messages = await bot.list_messages(box)
    if number > len(messages):
        raise MailError("No message with that number")
    full = await bot.get_message(box, messages[number - 1]["id"])
    await interaction.followup.send(ephemeral=True, **render(full))


@bot.tree.command(name="delete", description="Delete your temporary email")
async def delete(interaction: discord.Interaction):
    await interaction.response.defer(ephemeral=True)
    box = box_of(interaction)
    await bot.delete_box(box)
    bot.boxes.pop(str(interaction.user.id), None)
    bot.save()
    await interaction.followup.send("🗑️ Email deleted.", ephemeral=True)


@bot.tree.command(name="stats", description="Bot statistics (owner only)")
async def stats(interaction: discord.Interaction):
    if interaction.user.id != OWNER_ID:
        await interaction.response.send_message("Owner only.", ephemeral=True)
        return
    await interaction.response.send_message(
        f"Servers: {len(bot.guilds)}\nMailboxes: {len(bot.boxes)}\n"
        f"Ping: {round(bot.latency * 1000)} ms", ephemeral=True)


@bot.tree.error
async def on_command_error(interaction: discord.Interaction, error):
    original = getattr(error, "original", error)
    if isinstance(error, app_commands.CommandOnCooldown):
        text = f"Please wait {error.retry_after:.0f} seconds."
    elif isinstance(original, MailError):
        text = str(original)
    else:
        log.error("Command failed", exc_info=original)
        text = "Something went wrong. Please try again."
    send = interaction.followup.send if interaction.response.is_done() else interaction.response.send_message
    await send(f"⚠️ {text}", ephemeral=True)


if __name__ == "__main__":
    if not TOKEN or not OWNER_ID:
        raise SystemExit("DISCORD_TOKEN and OWNER_ID are required")
    bot.run(TOKEN, log_handler=None)
