#!/usr/bin/env python3
"""The iMac's own screens in every Revive Display language, drawn here on the Mac with macOS's own text engine
(render_text.swift: it shapes Arabic, Thai and Hindi, which Pillow here can't, and the iMac needs no extra font): <out>/<lang>/ready.png (5120 x 2880, the 5K panel, RGB), shutdown.png, restart.png
(text only, Plymouth centres it on black). The iMac picks the folder of /etc/wolfos/language (wolf-language).
  make_imac_screens.py <out folder>"""
import json, pathlib, subprocess, sys, tempfile
from PIL import Image

TEXTS = {   # Ready, the line under it, Shutting down, Restarting
    "en": ("Ready", "Connect with Ethernet, Thunderbolt or AirPlay", "Shutting down", "Restarting"),
    "es": ("Listo", "Conéctate por Ethernet, Thunderbolt o AirPlay", "Apagando", "Reiniciando"),
    "fr": ("Prêt", "Connectez-vous par Ethernet, Thunderbolt ou AirPlay", "Extinction", "Redémarrage"),
    "de": ("Bereit", "Per Ethernet, Thunderbolt oder AirPlay verbinden", "Wird ausgeschaltet", "Neustart"),
    "it": ("Pronto", "Collegati via Ethernet, Thunderbolt o AirPlay", "Spegnimento", "Riavvio"),
    "zh-Hans": ("就绪", "通过以太网、Thunderbolt 或 AirPlay 连接", "正在关机", "正在重新启动"),
    "pt-BR": ("Pronto", "Conecte por Ethernet, Thunderbolt ou AirPlay", "Desligando", "Reiniciando"),
    "ja": ("準備完了", "Ethernet、Thunderbolt、AirPlay で接続", "システム終了中", "再起動中"),
    "tr": ("Hazır", "Ethernet, Thunderbolt veya AirPlay ile bağlanın", "Kapatılıyor", "Yeniden başlatılıyor"),
    "id": ("Siap", "Sambungkan dengan Ethernet, Thunderbolt, atau AirPlay", "Mematikan", "Memulai ulang"),
    "ru": ("Готово", "Подключитесь через Ethernet, Thunderbolt или AirPlay", "Выключение", "Перезагрузка"),
    "uk": ("Готово", "Під’єднайтеся через Ethernet, Thunderbolt або AirPlay", "Вимкнення", "Перезапуск"),
    "pl": ("Gotowe", "Połącz przez Ethernet, Thunderbolt lub AirPlay", "Wyłączanie", "Ponowne uruchamianie"),
    "nl": ("Gereed", "Verbind met Ethernet, Thunderbolt of AirPlay", "Uitschakelen", "Herstarten"),
    "sv": ("Redo", "Anslut med Ethernet, Thunderbolt eller AirPlay", "Stänger av", "Startar om"),
    "da": ("Klar", "Forbind med Ethernet, Thunderbolt eller AirPlay", "Lukker ned", "Genstarter"),
    "ko": ("준비됨", "Ethernet, Thunderbolt 또는 AirPlay로 연결하세요", "시스템 종료 중", "재시동 중"),
    "zh-Hant": ("就緒", "請用乙太網路線、Thunderbolt 或 AirPlay 連線", "正在關機", "正在重新啟動"),
    "vi": ("Sẵn sàng", "Kết nối bằng Ethernet, Thunderbolt hoặc AirPlay", "Đang tắt máy", "Đang khởi động lại"),
    "cs": ("Připraveno", "Připojte přes Ethernet, Thunderbolt nebo AirPlay", "Vypínání", "Restartování"),
    "hu": ("Kész", "Csatlakoztass Etherneten, Thunderbolton vagy AirPlayen keresztül", "Leállás", "Újraindítás"),
    "ro": ("Gata", "Conectează prin Ethernet, Thunderbolt sau AirPlay", "Se oprește", "Se repornește"),
    "nb": ("Klar", "Koble til med Ethernet-kabel, Thunderbolt eller AirPlay", "Slår av", "Starter på nytt"),
    "fi": ("Valmis", "Yhdistä Ethernet-kaapelilla, Thunderboltilla tai AirPlaylla", "Sammutetaan", "Käynnistetään uudelleen"),
    "el": ("Έτοιμο", "Συνδεθείτε με καλώδιο Ethernet, Thunderbolt ή AirPlay", "Τερματισμός λειτουργίας", "Επανεκκίνηση"),
    "ar": ("جاهز", "اتصل عبر Ethernet أو Thunderbolt أو AirPlay", "جارٍ إيقاف التشغيل", "جارٍ إعادة التشغيل"),
    "th": ("พร้อม", "เชื่อมต่อด้วย Ethernet, Thunderbolt หรือ AirPlay", "กำลังปิดเครื่อง", "กำลังรีสตาร์ท"),
    "hi": ("तैयार", "Ethernet, Thunderbolt या AirPlay से कनेक्ट करें", "बंद हो रहा है", "रीस्टार्ट हो रहा है"),
}
# Under the QR code (it opens revivedisplay.com, where the Mac app is): helps a Mac without a working screen too.
APP = {"en": "Get the free Mac app", "es": "Descarga la app gratis para Mac", "fr": "Téléchargez l’app Mac gratuite",
       "de": "Hol dir die kostenlose Mac-App", "it": "Scarica l’app gratuita per Mac", "zh-Hans": "获取免费的 Mac App",
       "pt-BR": "Baixe o app grátis para Mac"}
APP["ja"] = "無料の Mac アプリを入手"
APP["tr"] = "Ücretsiz Mac uygulamasını edinin"
APP["id"] = "Dapatkan app Mac gratis"
APP["ru"] = "Скачайте бесплатное приложение для Mac"
APP["uk"] = "Завантажте безплатний застосунок для Mac"
APP["pl"] = "Pobierz bezpłatną aplikację na Maca"
APP["nl"] = "Download de gratis Mac-app"
APP["sv"] = "Hämta den gratis Mac-appen"
APP["da"] = "Hent den gratis Mac-app"
APP["ko"] = "무료 Mac 앱 받기"
APP["zh-Hant"] = "取得免費的 Mac App"
APP["vi"] = "Tải ứng dụng Mac miễn phí"
APP["cs"] = "Stáhněte si bezplatnou aplikaci pro Mac"
APP["hu"] = "Töltsd le az ingyenes Mac appot"
APP["ro"] = "Descarcă aplicația gratuită pentru Mac"
APP["nb"] = "Hent den gratis Mac-appen"
APP["fi"] = "Hanki ilmainen Mac-appi"
APP["el"] = "Κατεβάστε τη δωρεάν εφαρμογή για Mac"
APP["ar"] = "احصل على تطبيق Mac المجاني"
APP["th"] = "รับแอป Mac ฟรี"
APP["hi"] = "मुफ़्त Mac ऐप पाएँ"
QR = pathlib.Path(__file__).parent / "qr-revivedisplay.png"   # 25 x 25 modules, https://revivedisplay.com (segno, error level M)
# PostScript names (bold, regular); macOS falls back to its own fonts for any script a font lacks
FONTS = {"zh-Hans": ("HiraginoSansGB-W6", "HiraginoSansGB-W3"), "zh-Hant": ("PingFangTC-Semibold", "PingFangTC-Regular"),
         "ja": ("HiraginoSans-W6", "HiraginoSans-W3"),
         "ko": ("AppleSDGothicNeo-Bold", "AppleSDGothicNeo-Regular"), "th": ("Thonburi-Bold", "Thonburi"),
         "hi": ("KohinoorDevanagari-Semibold", "KohinoorDevanagari-Regular"), "ar": ("GeezaPro-Bold", "GeezaPro")}
LATIN = ("HelveticaNeue-Bold", "HelveticaNeue")
RENDER = pathlib.Path(__file__).parent / "render_text.swift"

def render(jobs, tmp):
    """jobs: [(key, lang, text, px, bold, rgb)] -> {key: (RGBA image, baseline from top, font ascent)}"""
    spec = []
    for i, (key, lang, text, px, bold, rgb) in enumerate(jobs):
        spec.append({"text": text, "font": FONTS.get(lang, LATIN)[0 if bold else 1], "px": px, "rgb": list(rgb),
                     "out": str(tmp / f"{i}.png")})
    (tmp / "jobs.json").write_text(json.dumps(spec, ensure_ascii=False))
    lines = subprocess.run(["swift", str(RENDER), str(tmp / "jobs.json")], capture_output=True, text=True, check=True).stdout
    info = {d["out"]: d for d in (json.loads(l) for l in lines.splitlines() if l.strip())}
    out = {}
    for (key, *_), sp in zip(jobs, spec):
        d = info[sp["out"]]
        out[key] = (Image.open(sp["out"]).convert("RGBA"), d["baseline"], d["ascent"])
    return out

LINES = ((64, True, 380, (242, 242, 248)), (30, False, 480, (150, 150, 166)), (26, True, 830, (210, 210, 220)),
         (24, False, 872, (150, 150, 166)))   # Ready, the line under it, the app line, revivedisplay.com: px, bold, y, colour

def ready(lines, w=5120, h=2880):
    # The panel's own size and plain RGB (no transparency): the player shows it 1:1, black stays black
    # (an RGBA picture came out blue and small on the 5K panel, 2026-12-14). Laid out on 1920 x 1080, scaled.
    # y is where the line's top (the font's ascent) sits, as Pillow placed it before.
    k = h / 1080
    img = Image.new("RGB", (w, h), (0, 0, 0))
    for (pic, base, asc), (_, _, y, _) in zip(lines, LINES):
        img.paste(pic, ((w - pic.width) // 2, round(y * k + asc - base)), pic)
    # QR code: black modules on a white tile with the 4-module quiet zone a phone camera needs
    q = Image.open(QR).convert("RGB")
    side = round(200 * k) // (q.width + 8) * (q.width + 8)
    tile = Image.new("RGB", (q.width + 8, q.width + 8), (255, 255, 255))
    tile.paste(q, (4, 4))
    tile = tile.resize((side, side), Image.NEAREST)
    img.paste(tile, ((w - side) // 2, round(590 * k)))
    return img

if __name__ == "__main__":
    out = pathlib.Path(sys.argv[1])
    k = 2880 / 1080
    jobs = []
    for lang, (big, small, down, again) in TEXTS.items():
        for i, text in enumerate((big, small, APP[lang])):
            px, bold, _, rgb = LINES[i]
            jobs.append(((lang, i), lang, text, round(px * k), bold, rgb))
        jobs.append(((lang, 3), "en", "revivedisplay.com", round(LINES[3][0] * k), False, LINES[3][3]))
        # Shutting down / Restarting: white, bold, on transparent (as make_boot_static.text_png); Plymouth centres them
        jobs.append(((lang, "down"), lang, down, 64, True, (255, 255, 255)))
        jobs.append(((lang, "again"), lang, again, 64, True, (255, 255, 255)))
    with tempfile.TemporaryDirectory() as tmp:
        pics = render(jobs, pathlib.Path(tmp))
    for lang in TEXTS:
        (out / lang).mkdir(parents=True, exist_ok=True)
        ready([pics[(lang, i)] for i in range(4)]).save(out / lang / "ready.png")
        pics[(lang, "down")][0].save(out / lang / "shutdown.png")
        pics[(lang, "again")][0].save(out / lang / "restart.png")
    print("iMac screens:", ", ".join(TEXTS))
