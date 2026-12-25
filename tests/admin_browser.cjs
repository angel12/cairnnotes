// Optional Chromium + Swift interoperability test. See docs/server-admin.md.
const net = require("node:net");
const { once } = require("node:events");
const { chromium } = require("playwright-core"),
  fs = require("node:fs"),
  cp = require("node:child_process"),
  assert = require("node:assert/strict"),
  crypto = require("node:crypto");
// Decode Chromium's actual pixels with the macOS barcode reader.
function scanQR(png) {
  return cp.execFileSync("swift", ["-e", `
    import Foundation
    import Vision
    let request = VNDetectBarcodesRequest()
    request.symbologies = [.qr]
    let image = FileHandle.standardInput.readDataToEndOfFile()
    try VNImageRequestHandler(data: image, options: [:]).perform([request])
    for result in request.results ?? [] {
      print(result.payloadStringValue ?? "")
    }
  `], { input: png, encoding: "utf8", timeout: 60000 }).trim();
}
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
    const errors = [];
    function observe() {
      p.setDefaultTimeout(10000);
      p.on("pageerror", (e) => errors.push(e.stack || e.message));
      p.on("console", (m) => {
        if (m.type() === "error" && m.location().url !== origin + "/favicon.ico")
          errors.push(m.text());
      });
    }
    async function press(button) {
      await button.click();
      await p.locator("body[aria-busy=true]").waitFor({ state: "detached" });
      assert.deepEqual(errors, []);
      assert.deepEqual(await p.locator(".error:visible").allTextContents(), []);
    }
    const fill = (k, v) => p.locator("[name=" + k + "]").fill(v),
      click = (name, scope = p) =>
        press(scope.getByRole("button", { name, exact: true })),
      submit = () => press(p.locator("form button")),
      code = () => p.locator("#code").inputValue(),
      close = () => click("Close"),
      row = (section, name) => p.locator("section")
        .filter({ has: p.getByRole("heading", { name: section }) })
        .getByRole("row")
        .filter({ has: p.getByRole("cell", { name, exact: true }) }),
      memberRow = (name) => row(/^Folder members/, name);
    async function checkMember(name, role) {
      const member = memberRow(name);
      assert.equal(await member.count(), 1);
      assert.deepEqual(
        (await member.getByRole("cell").allTextContents()).slice(0, 3),
        [name, "Joined", role],
      );
    }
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
      const pairing = await code();
      const qr = p.locator(".pairing-qr svg");
      const desktop = p.viewportSize();
      for (const viewport of [desktop, { width: 344, height: 720 }]) {
        await p.setViewportSize(viewport);
        const box = await qr.boundingBox();
        assert.ok(box.width >= 240 && Math.abs(box.width - box.height) < 1);
        assert.ok(box.x >= 0 && box.x + box.width <= viewport.width);
        assert.ok(scanQR(await qr.screenshot()) === "cairn-pair:" + pairing,
          "Rendered QR must recover the displayed pairing code");
      }
      await p.setViewportSize(desktop);
      const paired = JSON.parse(Buffer.from(pairing, "base64").toString());
      assert.equal(paired.key, privatePair.key);
      assert.notEqual(paired.token, privatePair.token);
      const download = await fetch(origin + "/v1/shares/" + paired.share + "/next/start", {
        headers: {Authorization: "Bearer " + paired.token},
      });
      assert.equal(download.status, 204);
      await close();
      await press(p.locator('button[data-action="revoke"]'));
      await p.getByRole("heading", { name: "Revoke device" }).waitFor();
      await p.getByText(/Update the pairing inventory/).waitFor();
      await close();
      await press(p.locator('button[data-action="revokePairing"]'));
      await p.getByRole("heading", { name: "Revoke paired device" }).waitFor();
      await p.getByText(/Other devices keep their access/).waitFor();
      const confirm = p.locator('[name="confirm"]');
      assert.ok(await confirm.evaluate((el) => el.validity.valueMissing));
      await confirm.check();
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
      await checkMember("Native", "viewer");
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
      await memberRow("Morgan").getByText("owner", { exact: true }).waitFor();
      await memberRow("Dev").getByText("viewer", { exact: true }).waitFor();
      assert.equal(await p.getByText("Native").count(), 0);
      probe(member, "sync", "web");
      p = admin;
      await click("Refresh");
      await checkMember("Browser", "viewer");
      await click("Make editor", memberRow("Browser"));
      await submit();
      await checkMember("Browser", "editor");
      await checkMember("Native", "viewer");
      await click("Remove", memberRow("Browser"));
      await p.locator("[name=confirm]").check();
      await submit();
      await p.getByRole("heading", { name: "Folder members · epoch 1", exact: true }).waitFor();
      assert.equal(await memberRow("Browser").count(), 0);
      await checkMember("Native", "viewer");
      probe(native, "sync");
      probe(member, "revoked", "web");
      await click("Sign-ins");
      await p.getByText("No app sign-ins yet.", { exact: true }).waitFor();
      await click("Monitoring");
      assert.deepEqual(
        (await row("Recent audit events", "console.newShare").getByRole("cell").allTextContents()).slice(1),
        ["console.newShare", "Morgan", "Research", "200"],
      );
      await click("Backups");
      await click("Create backup");
      await click("Verify");
      // Only Research has synced operations. The private vault is still empty.
      await p.getByText("Backup verified · 1 share", { exact: true }).waitFor();
      await click("Retention");
      await fill("inv", "11");
      // Hold the real preview until the policy has been edited in flight.
      await p.route(origin + "/app/api", async (route) => {
        const response = await route.fetch();
        await fill("inv", "12");
        await route.fulfill({ response });
      }, { times: 1 });
      await click("Preview cleanup");
      assert.equal(await p.locator("[name=inv]").inputValue(), "12");
      assert.equal(await p.locator("#plan").innerHTML(), "");
      await click("Preview cleanup");
      await p.getByText("Protected history").waitFor();
      assert.equal(await p.locator("[name=inv]").inputValue(), "12");
      await fill("inv", "13");
      assert.equal(await p.locator("#plan").innerHTML(), "");
      await click("Preview cleanup");
      await p.getByText("Protected history").waitFor();
      // A truncated state response must leave no stale review controls.
      await p.route(origin + "/app/api", (route) =>
        route.fulfill({ contentType: "application/json", body: "{" }), { times: 1 });
      await p.getByRole("button", { name: "Refresh", exact: true }).click();
      await p.locator("#notice.error").waitFor();
      assert.equal(await p.locator("#plan").innerHTML(), "");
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
      await row("Linked devices", "Field archive").getByText("editor", { exact: true }).waitFor();
      await click("Delete");
      await p.getByText(/Field archive .ready./).waitFor();
      await p.locator("[name=confirm]").check();
      await submit();
      await p.getByText(/1 of 2 folders are ready/).waitFor();
      await click("Get owner code", p.locator("dialog .bar").filter({ hasText: "Field archive" }));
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
      await checkMember("Folder", "viewer");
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
      assert.deepEqual(errors, []);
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
