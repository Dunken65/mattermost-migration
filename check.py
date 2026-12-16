"""Создание и независимая проверка данных учебной команды через API Mattermost."""
import hashlib
import json
import os
import sys
import time
from pathlib import Path
from urllib import request, error

root = "http://127.0.0.1:8065"
base = root + "/api/v4"
state = Path(os.environ["MM_STATE"]) / "control.json"
headers = {}
username = "pavel.mazaev"
team = "practice4"
channel = "migration-check"
texts = [
    "Начинаю проверку переноса данных из MySQL в PostgreSQL.",
    "Этот канал закрытый. После обновления проверю права доступа.",
    "Контрольная строка для проверки кодировки: ёж, № 4, 25 °C.",
    "После миграции сверю текст и идентификаторы всех четырёх сообщений."
]


def api(path, body=None, raw=False, content="application/json"):
    if body is not None and not isinstance(body, bytes):
        body = json.dumps(body).encode()
    req = request.Request(base + path, data=body, headers={**headers, "Content-Type": content})
    with request.urlopen(req, timeout=15) as result:
        if result.headers.get("Token"):
            headers["Authorization"] = "Bearer " + result.headers["Token"]
        return result.read() if raw else json.load(result)


def wait(version):
    for _ in range(120):
        try:
            with request.urlopen(base + "/system/ping", timeout=4) as res:
                v = res.headers.get("X-Version-Id", "")
                if json.load(res)["status"] == "OK" and v.startswith(version + "."):
                    with request.urlopen(root, timeout=10) as home:
                        if home.status == res.status == 200 and b"<html" in home.read().lower():
                            print(f"Mattermost {version}   GET / -> HTTP 200   GET /api/v4/system/ping -> HTTP 200")
                            return
        except (OSError, ValueError):
            pass
        time.sleep(2)
    raise SystemExit("Ошибка проверки версии или HTTP")


def login():
    return api("/users/login", {"login_id": username, "password": os.environ["MM_ADMIN_PASSWORD"]})


def seed():
    try:
        api("/users", {"email": "mazaev@example.invalid", "username": username,
                       "first_name": "Павел", "last_name": "Мазаев", "locale": "ru",
                       "password": os.environ["MM_ADMIN_PASSWORD"]})
    except error.HTTPError as ex:
        if ex.code not in (400, 403):
            raise
    user = login()
    assert "system_admin" in user["roles"]
    # Сохраняем картинку как пользовательский файл в общем томе.
    image = api("/users/me/image", raw=True)
    data = b'--mm4\r\nContent-Disposition: form-data; name="image"; filename="p.png"\r\nContent-Type: image/png\r\n\r\n'+image+b'\r\n--mm4--\r\n'
    api("/users/me/image", data, True, "multipart/form-data; boundary=mm4")
    teams = [t for t in api("/users/me/teams") if t["name"] == team]
    t = teams[0] if teams else api("/teams", {"name": team, "display_name": "Практическая № 4", "type": "I"})
    channels = [ch for ch in api("/users/me/teams/"+t["id"]+"/channels") if ch["name"] == channel]
    ch = channels[0] if channels else api("/channels", {"team_id": t["id"], "name": channel,
        "display_name": "Проверка миграции", "type": "P"})
    posts = api("/channels/"+ch["id"]+"/posts")["posts"]
    wanted = {}
    for message in texts:
        matching = [p for p in posts.values() if p["message"] == message]
        assert len(matching) <= 1
        post = matching[0] if matching else api("/posts", {"channel_id": ch["id"], "message": message})
        wanted[post["id"]] = message
    ref = dict(team=t["id"], user=user["id"], channel=ch["id"], posts=wanted,
               avatar=hashlib.sha256(api("/users/me/image", raw=True)).hexdigest())
    state.write_text(json.dumps(ref, ensure_ascii=False, indent=2))
    print("Admin:", username, "| Team:", t["display_name"], "| Private channel:", ch["display_name"])


def verify():
    ref = json.loads(state.read_text())
    user = login()
    assert user["id"] == ref["user"] and "system_admin" in user["roles"]
    ch = api("/channels/"+ref["channel"])
    assert ch["type"] == "P" and ch["team_id"] == ref["team"] and ch["name"] == channel
    posts = api("/channels/"+ch["id"]+"/posts")["posts"]
    assert len(ref["posts"]) == 4
    for key, text in ref["posts"].items():
        assert posts[key]["message"] == text and posts[key]["user_id"] == ref["user"]
        assert sum(p["message"] == text for p in posts.values()) == 1
        print("OK", key, text)
    assert hashlib.sha256(api("/users/me/image", raw=True)).hexdigest() == ref["avatar"]
    print("PASS: 4/4 posts, IDs, author, private channel, avatar SHA-256")


if __name__ == "__main__":
    action = sys.argv[1]
    wait("9.5.0" if action == "seed" else "12.0.1")
    if action == "seed":
        seed()
    verify()
