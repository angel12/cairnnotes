// Optional Chromium + Swift interoperability test. See docs/server-admin.md.
const net = require("node:net");
const { once } = require("node:events");
const { chromium } = require("playwright-core"),
  fs = require("node:fs"),
  cp = require("node:child_process"),
  assert = require("node:assert/strict"),
  crypto = require("node:crypto");
async function run() {
  const listener = net.createServer().listen(0, "127.0.0.1");
  await once(listener, "listening");
  const port = String(listener.address().port);
  listener.close();
  const dir = fs.mkdtempSync("/tmp/cairn-console-"),
    origin = "http://127.0.0.1:" + port,
    key = crypto.randomBytes(32).toString("hex");
  const privatePair = {
    server: origin, share: crypto.randomBytes(16).toString("hex"),
    token: crypto.randomBytes(32).toString("hex"), key: crypto.randomBytes(32).toString("base64"),
  };
  fs.writeFileSync(dir + "/grants", JSON.stringify([{
    share: privatePair.share, write: true,
    token_hash: crypto.createHash("sha256").update(privatePair.token).digest("hex"),
  }]), { mode: 0o600 });
  const server = cp.spawn(
    "target/debug/cairn-server",
    [dir + "/data.db", dir + "/grants"],
    {
      env: {
        ...process.env,
        CAIRN_BIND: "127.0.0.1",
        CAIRN_PORT: port,
        CAIRN_WEB_BACKUPS: dir + "/copies",
        CAIRN_WEB_ORIGIN: origin,
        CAIRN_WEB_BOOTSTRAP: key,
      },
      stdio: ["ignore", "pipe", "inherit"],
    },
  );
  function probe(pair, action, device = "client") {
    const folder = dir + "/" + device;
    fs.mkdirSync(folder + "/Vault/Folder", { recursive: true });
    if (device === "owner" || device === "original")
      fs.writeFileSync(folder + "/Vault/Folder/Test.md", "web and native");
    return cp
      .execFileSync(
        "target/vault-sync-probe",
        [folder, action, "Folder", "viewer"],
        {
          input: pair + "\n",
          encoding: "utf8",
        },
      )
      .trim();
  }
  try {
    const [message] = await Promise.race([
      once(server.stdout, "data"),
      once(server, "exit"),
    ]);
    assert.equal(String(message).trim(), origin);
    const browser = await chromium.launch();
    let p = await browser.newPage();
    function observe() {
      p.setDefaultTimeout(10000);
      p.on("pageerror", (e) => console.log(e));
      p.on("console", (m) => {
        if (m.type() === "error") console.log(m.text());
      });
    }
    const fill = (k, v) => p.locator("[name=" + k + "]").fill(v),
      click = (name) =>
        p.getByRole("button", { name, exact: true }).first().click(),
      submit = () => p.locator("form button").click(),
      code = () => p.locator("#code").inputValue(),
      close = () => click("Close");
    async function creds(email) {
      await fill("email", email + "@example.net");
      await fill("password", "smoke");
      if (await p.locator("[name=repeat]").count())
        await fill("repeat", "smoke");
    }
    try {
      observe();
      await p.goto(origin + "/app/");
      await fill("key", key);
      await fill("name", "Morgan");
      await creds("morgan");
      await submit();
      await click("Users");
      await click("Add user");
      await fill("name", "Dev");
      await creds("dev");
      await submit();
      await click("Dev");
      await click("Shares");
      await click(privatePair.share.slice(0, 12) + "…");
      await click("Pair another device");
      await fill("code", Buffer.from(JSON.stringify(privatePair)).toString("base64"));
      await submit();
      await p.locator(".pairing-qr svg").waitFor();
      const paired = JSON.parse(Buffer.from(await code(), "base64").toString());
      assert.equal(paired.key, privatePair.key);
      assert.notEqual(paired.token, privatePair.token);
      const download = await fetch(origin + "/v1/shares/" + paired.share + "/next/start", {
        headers: {Authorization: "Bearer " + paired.token},
      });
      assert.equal(download.status, 204);
      await close();
      await p.locator('button[data-action="revokePairing"]').click();
      await p.locator('[name="confirm"]').check();
      await submit();
      await p.locator('button[data-action="revokePairing"]').waitFor({state: "detached"});
      assert.equal((await fetch(origin + "/v1/shares/" + paired.share + "/next/start", {
        headers: {Authorization: "Bearer " + paired.token},
      })).status, 403);
      await click("← Shares");
      await click("New share");
      await fill("name", "Research");
      await submit();
      await p.getByText(/Keep this owner/).waitFor();
      const master = await code();
      await close();
      await click("Owner controls");
      await fill("code", master);
      await submit();
      async function invite(label) {
        await click("Invite member");
        await fill("label", label);
        await fill("hours", "2");
        await submit();
        const c = await code();
        await close();
        return c;
      }
      const native = probe(await invite("Native"), "claim");
      probe(master, "sync", "owner");
      probe(native, "sync");
      assert.equal(
        fs.readFileSync(dir + "/client/Vault/Folder/Test.md", "utf8"),
        "web and native",
      );
      await click("Refresh");
      await p.getByText("Joined").waitFor();
      const web = await invite("Browser");
      const admin = p;
      p = await browser.newPage({ viewport: { width: 390, height: 844 } });
      observe();
      await p.goto(origin + "/app/#invite=" + web);
      await creds("dev");
      await submit();
      await click("Accept invitation");
      await p.getByText(/Invitation accepted/).waitFor();
      const member = await code();
      await close();
      await p.getByText("Your devices").waitFor();
      await p.getByText("Morgan").waitFor();
      assert.equal(await p.getByText("Native").count(), 0);
      probe(member, "sync", "web");
      p = admin;
      await click("Refresh");
      await p.getByText("Joined").nth(1).waitFor();
      await click("Make editor");
      await submit();
      await p.getByText("Make viewer").waitFor();
      await click("Remove");
      await p.locator("[name=confirm]").check();
      await submit();
      await p.getByText(/epoch 1/).waitFor();
      probe(native, "sync");
      probe(member, "revoked", "web");
      await click("Sign-ins");
      await p
        .getByRole("heading", { name: /Sign-ins/i })
        .first()
        .waitFor();
      await click("Monitoring");
      await p.getByText("Recent audit events").waitFor();
      await p.getByText("console.newShare").first().waitFor();
      await click("Backups");
      await click("Create backup");
      await click("Verify");
      await p.getByText(/Backup verified/).waitFor();
      await click("Retention");
      await click("Preview cleanup");
      await p.getByText("Protected history").waitFor();
      await click("Overview");
      await p.getByText("Recent shares").waitFor();
      // A different administrator creates and syncs a folder. Delete that
      // account from the first browser without entering the old owner code.
      await click("Users");
      await click("Dev");
      await click("Edit profile");
      await p.locator("[name=admin]").check();
      await submit();
      await p.getByText("Changes saved").waitFor();
      p = await browser.newPage();
      observe();
      await p.goto(origin + "/app/");
      await creds("dev");
      await submit();
      await click("New share");
      await fill("name", "Field archive");
      await submit();
      await p.getByText(/Keep this owner/).waitFor();
      const old = await code();
      await close();
      probe(old, "sync", "original");
      const guest = probe(probe(old, "invite", "original"), "claim");
      // Create a second, legacy folder with no encrypted browser envelope.
      const legacy = {
        server: origin,
        share: crypto.randomBytes(16).toString("hex"),
        key: crypto.randomBytes(32).toString("base64"),
        token: crypto.randomBytes(32).toString("hex"),
        owner: true,
        folderOnly: true,
      };
      const legacyCode = Buffer.from(JSON.stringify(legacy)).toString("base64");
      const res = await p.request.post(origin + "/app/api", {
        headers: { Origin: origin, "X-Cairn-Console": "1" },
        data: {
          action: "newShare",
          name: "Legacy",
          share: legacy.share,
          hash: crypto.createHash("sha256").update(legacy.token).digest("hex"),
        },
      });
      assert.equal(res.status(), 200);
      probe(legacyCode, "sync", "originalLegacy");
      p = admin;
      await click("Refresh");
      await p.getByText("Field archive").waitFor();
      await click("Delete");
      await p.getByText(/Field archive .ready./).waitFor();
      await p.locator("[name=confirm]").check();
      await submit();
      await p.getByText(/1 of 2 folders are ready/).waitFor();
      await p
        .locator("dialog .bar")
        .filter({ hasText: "Field archive" })
        .getByRole("button", { name: "Get owner code" })
        .click();
      await p.getByText(/replacement owner code/).waitFor();
      const replacement = await code();
      const parse = (c) => JSON.parse(Buffer.from(c, "base64"));
      assert.notEqual(parse(old).token, parse(replacement).token);
      assert.equal(parse(old).key, parse(replacement).key);
      probe(old, "revoked", "original");
      probe(replacement, "sync", "successor");
      assert.equal(
        fs.readFileSync(dir + "/successor/Vault/Folder/Test.md", "utf8"),
        "web and native",
      );
      probe(guest, "sync", "survivor");
      await close();
      await p.reload();
      await click("Shares");
      await click("Field archive");
      await click("Get owner code");
      assert.equal(await code(), replacement);
      await close();
      await p.getByText("Joined").waitFor();
      await click("Shares");
      await click("Legacy");
      await click("Recover owner code");
      await fill("code", legacyCode);
      await submit();
      await p.getByText(/replacement owner code/).waitFor();
      const migrated = await code();
      assert.equal(parse(migrated).key, legacy.key);
      assert.notEqual(parse(migrated).token, legacy.token);
      probe(legacyCode, "revoked", "originalLegacy");
      probe(migrated, "sync", "migrated");
      console.log(
        "browser smoke, encrypted ownership transfer and legacy recovery passed",
      );
    } finally {
      await browser.close();
    }
  } finally {
    if (server.exitCode === null) {
      server.kill();
      await once(server, "exit");
    }
    fs.rmSync(dir, { recursive: true, force: true });
  }
}
run().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
