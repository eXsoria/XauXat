#!/usr/bin/env python3
"""Offline preparation only. Never deploys, signs or contacts any service."""
import argparse
from datetime import date
import hashlib
from html import escape
import json
from pathlib import Path
import re
import tempfile
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[2]
LEGAL = ROOT / "docs/xauxat/legal"
SCHEMA = json.loads((LEGAL / "company/example.json").read_text(encoding="utf-8"))
DRAFT = "RASCUNHO — NÃO PUBLICAR / DRAFT — DO NOT PUBLISH"
LANGS = ("pt", "en")


def require(ok, msg):
    if not ok:
        raise ValueError(msg)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def unique(pairs):
    require(len(dict(pairs)) == len(pairs), "Duplicate JSON field")
    return dict(pairs)


def check_shape(obj, model, key="config"):
    require(type(obj) is type(model), "Invalid type: " + key)
    if isinstance(model, dict):
        require(obj.keys() == model.keys(), "Missing or unexpected fields: " + key)
        for k in model:
            check_shape(obj[k], model[k], key + "." + k)
    elif isinstance(model, str):
        require(obj.isprintable() and obj == obj.strip(), "Invalid whitespace: " + key)


def filled(value, key):
    require(value and not re.search(
        r"(?i)\b(todo|tbd|pending|pendente|placeholder|exemplo|example|por confirmar|null|undefined|dummy|test|teste|rascunho|draft)\b|[\[\]{}<>]", value),
        "Incomplete: " + key)


def domain(host):
    require(re.fullmatch(r"(?=.{4,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}", host)
            and host.lower().split(".")[-1] not in ("invalid", "local", "localhost", "internal"),
            "Invalid public domain")


def validate(c, private):
    for k, v in c.items():
        if k in ("approval", "proof") or (k == "dpo_email" and not v):
            continue
        if isinstance(v, dict):
            for lang, sentence in v.items():
                filled(sentence, k + "." + lang)
                require(len(sentence) >= 20, "Provide full details: " + k)
            require(v["pt"] != v["en"], "Translate " + k)
            continue
        filled(v, k)
        if k.endswith("_url"):
            url = urlsplit(v)
            require(url.scheme == "https" and url.hostname and url.netloc == url.hostname and
                    not url.query and not url.fragment and re.fullmatch(r"[/A-Za-z0-9._~-]*", url.path)
                    and ".." not in url.path and "//" not in url.path, "Invalid URL: " + k)
            domain(url.hostname)
        if k.endswith("_email"):
            require(re.fullmatch(r"[\w.+-]+@[^@]+", v, re.ASCII) and ".." not in v and
                    not v.startswith(".") and ".@" not in v, "Invalid email: " + k)
            domain(v.split("@")[1])
    n = c["nipc"]
    require(re.fullmatch(r"[5-9]\d{8}", n, re.ASCII) and
            ((11 - sum(int(x) * w for x, w in zip(n, range(9, 1, -1))) % 11) % 11) % 10 == int(n[-1]),
            "Invalid NIPC")
    require(re.fullmatch(r"\+[1-9][0-9]{7,14}", c["phone"]), "Use international phone format")
    require(re.fullmatch(r"[0-9][A-Za-z0-9.-]{0,31}", c["version"]), "Invalid version")
    require(c["article_110"] in ("micro", "not_applicable"), "Decide article 110")
    require(date.fromisoformat(c["date"]).isoformat() == c["date"], "Invalid date")
    for topic, proof in c["proof"].items():
        file = (private / proof["file"]).resolve()
        require(file.is_relative_to(private) and file.is_file() and file.stat().st_size and
                sha(file.read_bytes()) == proof["sha256"], "Missing or changed evidence: " + topic)


def replace(text, old, new):
    require(text.count(old) == 1, "Review changed template: " + old[:50])
    return text.replace(old, new)


def render(c, lang, kind):
    pt = lang == "pt"
    def t(a, b):
        return a if pt else b

    def v(k):
        val = c[k]
        if isinstance(val, dict):
            val = val[lang]
        return val or f"⟦{k}⟧"

    url = v("base_url").rstrip("/") + "/" + lang + "/"
    stamp = v("date") + " · " + t("Versão ", "Version ") + v("version")
    name = v("legal_name")
    company = (name + " · NIPC " + v("nipc") + "\n" +
               t("Registo comercial em ", "Commercial registration at ") + v("registry") + "\n" +
               t("Sede em ", "Registered office at ") + v("address") + "\n" +
               t("Telefone ", "Telephone ") + v("phone"))
    contacts = "\n".join([t("Apoio e reclamações", "Support and complaints") + " · " + v("support_email"),
                          t("Privacidade", "Privacy") + " · " + v("privacy_email"),
                          t("Denúncias", "Report abuse") + " · " + v("abuse_email")])
    if c["dpo_email"]:
        contacts += "\n" + t("Encarregado de proteção de dados", "Data protection officer") + " · " + v("dpo_email")
    external = t("Podes contactar-nos sem instalar a app ou subscrever o Plus.",
                 "You can reach us without installing the app or subscribing to Plus.")
    consumer = (t("Livro de Reclamações Eletrónico", "Electronic complaints book") + " · " + v("lre_url") +
                "\n" + t("Resolução alternativa de litígios", "Alternative dispute resolution") +
                " · " + v("ral_name") + "\n" + v("ral_url") + "\n" + v("ral_scope"))
    if kind == "support":
        return "\n\n".join(["XauXat · " + t("Apoio", "Support"), company, external, contacts,
                              t("Não envies PINs, chaves ou conversas completas.",
                                "Do not send PINs, keys or entire conversations."), consumer]) + "\n"
    text = (LEGAL / f"{kind.title()}-{lang}.txt").read_text(encoding="utf-8")
    top, rest = text.split("\n\n", 1)
    require(top.startswith("XauXat ") and len(top.splitlines()) == 3, "Use original template")
    text = "\n".join(top.splitlines()[:2]) + "\n" + stamp + "\n\n" + rest
    intro = text.split("\n\n")[2]
    first = company + "\n\n" + external + "\n" + contacts + "\n" + url + "support/"
    apple = v("apple_provider") + " · " + v("apple_role")
    notice = ""
    if kind == "terms":
        intro_new = replace(intro, t("do projeto Exsoria", "by the Exsoria project"),
                            t("de ", "by ") + name)
        first += "\n\n" + apple + "\n\n" + consumer + "\n\n" + url + "privacy/"
        if c["article_110"] == "micro":
            notice = t(
                "AVISO IMPORTANTE · ARTIGO 110.º\n" + name + " é uma microempresa que, no setor das comunicações eletrónicas, oferece apenas comunicações interpessoais independentes de números. Por força do artigo 110.º da Lei das Comunicações Eletrónicas, beneficia da isenção prevista para este tipo de empresa no capítulo I do título V, com exceção dos artigos 110.º e 111.º. Manténs a proteção contra discriminação e os direitos que resultam das demais normas aplicáveis. Guarda esta informação com as condições do serviço.",
                "IMPORTANT NOTICE · ARTICLE 110\n" + name + " is a microenterprise providing only number-independent interpersonal communications services in the electronic communications sector. Under Article 110 of the Portuguese Electronic Communications Law, it is exempt from Chapter I of Title V except for Articles 110 and 111. You remain protected against discrimination and retain your rights under other applicable laws. Keep this notice with the terms of service.") + "\n" + stamp + "\n\n"
    else:
        intro_new = replace(intro, t("A equipa do projeto Exsoria", "The Exsoria project team"), name)
        first = t("Responsável pelo tratamento", "Data controller") + "\n" + first + "\n\n" + url + "terms/"
        # Fail closed on ambiguous template changes. Replace actual retention claims.
        text = replace(text, t("Não há um prazo fixo em dias para essas entradas.",
                               "There is no fixed time limit in days for these records."), v("notifications"))
        text = replace(text, t("Os registos de contacto mantêm-se até serem eliminados.",
                               "Contact records remain until deleted."), "").replace(".  ", ". ")
        text = replace(text, t("A duração depende da rotação dos registos e de eventuais necessidades de investigação ou conservação legal.",
                               "Retention depends on log rotation and any investigation or legal preservation requirements."), v("logs_retention"))
        for start, content in [
            (t("O perfil de apoio está configurado", "The support profile is configured"), v("support_retention")),
            (t("Os fornecedores de alojamento, os operadores", "Hosting providers, operators"),
             "\n\n".join([apple, v("recipients"), v("other_retention"), v("transfers"), v("safeguards")]))]:
            matches = [p for p in text.split("\n\n") if p.startswith(start)]
            require(len(matches) == 1, "Review privacy template: " + start)
            text = replace(text, matches[0], content)
    return notice + replace(text, intro, intro_new + "\n\n" + first).rstrip() + "\n"


def page(lang, kind, body, preview):
    title = {"pt": {"terms": "Condições", "privacy": "Privacidade", "support": "Apoio"},
             "en": {"terms": "Terms", "privacy": "Privacy", "support": "Support"}}
    nav = " · ".join(f'<a href="../{k}/">{label}</a>' for k, label in title[lang].items())
    other = "pt" if lang == "en" else "en"
    nav += f' · <a href="../../{other}/{kind}/">{other.upper()}</a>'
    warning = f"<strong>{DRAFT}</strong>" if preview else ""
    content = escape(body)
    if body.startswith(("AVISO IMPORTANTE", "IMPORTANT NOTICE")):
        first, rest = content.split("\n\n", 1)
        content = f"<strong>{first}</strong>\n\n{rest}"
    return (f'<!doctype html><html lang="{lang}"><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            f'<title>XauXat · {title[lang][kind]}</title>'
            '<style>body{font:1.1rem/1.6 system-ui;max-width:45rem;margin:auto;padding:1rem}'
            'main{white-space:pre-wrap;overflow-wrap:anywhere}strong{background:#ffea92}'
            'nav{margin-bottom:2rem}</style>'
            f'<nav>{nav} · <a href="document.txt" download>TXT ↓</a></nav>'
            f'{warning}<main>{content}</main></html>\n')


def build(c):
    return {(lang, kind): render(c, lang, kind)
            for lang in LANGS for kind in ("terms", "privacy", "support")}


def digest(c, texts):
    data = {k: v for k, v in c.items() if k != "approval"}
    data["pages"] = [page(lang, kind, body, False) for (lang, kind), body in texts.items()]
    return sha(json.dumps(data, sort_keys=True).encode())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["preview", "release", "apply"])
    parser.add_argument("config", type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--confirm")
    args = parser.parse_args()
    file = args.config.resolve()
    require(not file.is_relative_to(ROOT), "Keep company records outside checkout")
    c = json.loads(file.read_text(encoding="utf-8-sig"), object_pairs_hook=unique)
    check_shape(c, SCHEMA)
    preview = args.mode == "preview"
    if not preview:
        validate(c, file.parent)
    texts = build(c)
    fingerprint = digest(c, texts)
    if not preview:
        a = c["approval"]
        filled(a["by"], "approver")
        require(a["approved"] and a["digest"] == fingerprint and
                date.fromisoformat(a["date"]) <= date.today(), "Missing or stale approval")
    if args.mode == "apply":
        require(not args.out and args.confirm == fingerprint, "Supply --confirm with approved digest")
        with tempfile.TemporaryDirectory(dir=LEGAL) as temp:
            for (lang, kind), body in texts.items():
                if kind != "support":
                    (Path(temp) / f"{kind.title()}-{lang}.txt").write_bytes(body.encode())
            for path in Path(temp).iterdir():
                path.replace(LEGAL / path.name)
    else:
        require(args.out and not args.confirm, "Supply --out for a new external directory")
        out = args.out.resolve()
        require(not out.exists() and not out.is_relative_to(ROOT), "Use a fresh directory outside checkout")
        out.mkdir(parents=True)
        for (lang, kind), body in texts.items():
            dest = out / lang / kind
            dest.mkdir(parents=True)
            content = (DRAFT + "\n\n" if preview else "") + body
            (dest / "document.txt").write_bytes(content.encode())
            (dest / "index.html").write_bytes(page(lang, kind, body, preview).encode())
        index = ('<!doctype html><html lang="pt"><meta charset="utf-8"><title>XauXat</title>' +
                 (DRAFT if preview else "") +
                 '<p><a href="pt/support/">XauXat · Português</a> · '
                 '<a href="en/support/">English</a></p></html>\n')
        (out / "index.html").write_bytes(index.encode())
    print(DRAFT if preview else args.mode, fingerprint)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as exc:
        raise SystemExit(str(exc))
