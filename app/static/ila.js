"use strict";

const $ = id => document.getElementById(id);

let profile = null;
let pending = null;
let busy = false;
let editing = false;
let history = [];

async function api(url, data, auth = false) {
    const opts = {cache: "no-store"};

    if (data) {
        opts.method = "POST";
        opts.headers = {"Content-Type": "application/json"};
        opts.body = JSON.stringify(data);
    }

    if (auth) {
        opts.headers.Authorization =
            "Bearer " + $("owner-token").value;
    }

    const res = await fetch(url, opts);
    const j = await res.json();

    if (!res.ok) {
        throw Error(
            typeof j.detail === "string"
                ? j.detail
                : "Request failed (" + res.status + ")"
        );
    }

    return j;
}

function msg(role, text, meta = "") {
    const el = document.createElement("div");

    el.className = "msg " +
        (role === "user" ? "user-msg" : "bot-msg");

    el.textContent =
        (role === "user" ? "You: " : "ILA: ") + text;

    if (meta) {
        const s = document.createElement("div");
        s.className = "src-box";
        s.textContent = meta;
        el.append(s);
    }

    $("chat").append(el);
    $("chat").scrollTop = $("chat").scrollHeight;

    return el;
}

function toggleBlowout() {
    const on = $("aiPanel").classList.toggle("expanded");

    $("aiBackdrop").classList.toggle("active", on);

    if ($("expandLabel")) {
        $("expandLabel").textContent =
            on ? "Close (Esc)" : "Expand";
    }

    document.body.style.overflow = on ? "hidden" : "";
}

function closeBlowout() {
    if ($("aiPanel").classList.contains("expanded")) {
        toggleBlowout();
    }
}

function askPreset(text) {
    if (!busy) {
        $("q").value = text;
        send();
    }
}

async function send() {
    let q = $("q").value.trim();

    if (!q || busy) return;

    busy = true;
    $("btn").disabled = true;
    $("q").value = "";

    msg("user", q);

    const thinking = msg("assistant", "Thinking…");

    try {
        const d = await api("/api/chat", {
            query: q,
            history: history.slice(-6)
        });

        thinking.remove();

        msg(
            "assistant",
            d.answer,
            d.mode + " · profile revision " +
            d.profile_revision + " · " +
            d.local_sources.join(" · ")
        );

        history.push(
            {role: "user", text: q},
            {role: "assistant", text: d.answer.slice(0, 3000)}
        );

        history = history.slice(-20);

    } catch (e) {
        thinking.remove();
        msg("assistant", e.message);

    } finally {
        busy = false;
        $("btn").disabled = false;
        $("q").focus();
    }
}

function opt(v, t) {
    const o = document.createElement("option");
    o.value = v;
    o.textContent = t;
    return o;
}

function invalidate() {
    pending = null;
    $("approve-btn").disabled = true;
    $("review").hidden = true;
}

function load() {
    invalidate();

    const r = profile.records.find(
        x => x.id === $("record-choice").value
    );

    $("record-id").value = r?.id || "";
    $("record-id").readOnly = !!r;
    $("record-category").value = r?.category || "experience";
    $("record-topic").value = r?.topic || "";
    $("record-content").value = r?.content || "";
}

function render(p) {
    profile = p;

    $("revision-status").textContent =
        "Profile revision " + p.revision;

    const maps = {
        projects: "project-records",
        proficiencies: "skill-records",
        experience: "experience-records",
        education: "education-records",
        certifications: "education-records"
    };

    for (const id of new Set(Object.values(maps))) {
        $(id).replaceChildren();
    }

    const artwork = {
        "ila-project": "k8-llm.png",
        rhomes: "rhomes.png",
        cybersmarter: "CyberSmarter.png",
        firstlight: "firstlight.png"
    };

    for (const r of p.records) {
        if (!maps[r.category]) continue;

        const el = document.createElement("article");
        el.className = "card";

        const h = document.createElement("h3");
        const t = document.createElement("p");

        h.textContent = r.topic;
        t.textContent = r.content;

        if (artwork[r.id]) {
            const image = document.createElement("img");
            image.src = "/public/" + artwork[r.id];
            image.alt = r.topic;
            image.className = "project-logo-img";
            el.append(image);
        }

        el.append(h, t);

        const link = r.content.match(
            /https:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/
        );

        if (r.category === "projects" && link) {
            const a = document.createElement("a");
            a.href = link[0].replace(/\.$/, "");
            a.textContent = "View repository";
            a.target = "_blank";
            a.rel = "noopener noreferrer";
            el.append(a);
        }

        $(maps[r.category]).append(el);
    }

    $("record-choice").replaceChildren(
        opt("", "Add new entry"),
        ...p.records.map(r => opt(r.id, r.topic))
    );

    $("record-category").replaceChildren(
        ...[
            "identity", "proficiencies", "experience",
            "projects", "education", "certifications",
            "architecture", "security"
        ].map(c => opt(c, c))
    );

    load();
}

function record() {
    const r = {
        id: $("record-id").value.trim(),
        category: $("record-category").value,
        topic: $("record-topic").value.trim(),
        content: $("record-content").value.trim()
    };

    if (
        !/^[a-z0-9][a-z0-9-]{0,63}$/.test(r.id)
        || !r.topic
        || !r.content
    ) {
        throw Error("Complete all record fields.");
    }

    if (
        !$("record-choice").value
        && profile.records.some(x => x.id === r.id)
    ) {
        throw Error("Select the existing entry instead.");
    }

    return r;
}

function preview() {
    const r = record();

    const old = profile.records.find(x => x.id === r.id);

    pending = {
        record: r,
        expected_revision: profile.revision
    };

    $("review").textContent =
        "BEFORE\n" + (old?.content || "(New entry)") +
        "\n\nAFTER\n" + r.content;

    $("review").hidden = false;
    $("approve-btn").disabled = false;
}

async function action(fn) {
    if (editing) return;

    editing = true;

    const ids = [
        "record-choice", "record-id", "record-category",
        "record-topic", "record-content", "draft-instruction",
        "draft-btn", "preview-btn", "approve-btn", "owner-token"
    ];

    ids.forEach(id => $(id).disabled = true);

    try {
        await fn();

    } catch (e) {
        $("editor-status").textContent = e.message;

    } finally {
        editing = false;
        ids.forEach(id => $(id).disabled = false);
        $("approve-btn").disabled = !pending;
    }
}

document.addEventListener("DOMContentLoaded", async () => {
    document.addEventListener("keydown", e => {
        if (e.key === "Escape") closeBlowout();
    });

    $("record-choice").onchange = load;

    for (const id of [
        "record-id", "record-category",
        "record-topic", "record-content"
    ]) {
        $(id).oninput = invalidate;
    }

    $("preview-btn").onclick = () => action(() => preview());

    $("draft-btn").onclick = () => action(async () => {
        invalidate();

        const instruction =
            $("draft-instruction").value.trim();

        if (!instruction) {
            throw Error("Enter your draft instruction.");
        }

        const d = await api("/api/profile/propose", {
            record: record(),
            instruction,
            expected_revision: profile.revision
        }, true);

        $("record-content").value = d.record.content;
        preview();
    });

    $("approve-btn").onclick = () => action(async () => {
        if (!pending) return;

        const d = await api(
            "/api/profile/approve",
            pending,
            true
        );

        render(d.profile);

        $("editor-status").textContent =
            "Saved revision " + d.profile.revision +
            ". Ask ILA or download the new CV.";
    });

    try {
        render(await api("/api/profile"));
    } catch (e) {
        $("revision-status").textContent = e.message;
    }
});
