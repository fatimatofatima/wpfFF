#!/usr/bin/env python3
import argparse, sys, time
from datetime import datetime, timedelta
try:
    from zoneinfo import ZoneInfo
except Exception:
    print("Python>=3.9 مطلوب (zoneinfo).", file=sys.stderr); sys.exit(1)

def parse_dt(tz: ZoneInfo, s: str) -> datetime:
    s = s.strip().replace("T", " ")
    fmts = ["%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M"]
    for f in fmts:
        try:
            dt = datetime.strptime(s, f)
            return dt.replace(tzinfo=tz)
        except ValueError:
            pass
    print("تنسيق وقت غير صالح. استخدم: YYYY-MM-DD HH:MM[:SS]", file=sys.stderr)
    sys.exit(1)

def fmt_hms(total_sec: int) -> str:
    if total_sec < 0: total_sec = 0
    d = total_sec // 86400
    h = (total_sec % 86400) // 3600
    m = (total_sec % 3600) // 60
    s = total_sec % 60
    pref = f"{d}d " if d else ""
    return f"{pref}{h:02d}:{m:02d}:{s:02d}"

def draw(user: str, end_dt: datetime, tz: ZoneInfo):
    try:
        while True:
            now = datetime.now(tz)
            rem = int((end_dt - now).total_seconds())
            # شاشة نظيفة
            sys.stdout.write("\033[2J\033[H")
            sys.stdout.write("لوحة انتهاء حظر سناب\n")
            sys.stdout.write("──────────────────────\n")
            sys.stdout.write(f"المستخدم : {user}\n")
            sys.stdout.write(f"ينتهي عند: {end_dt.strftime('%Y-%m-%d %H:%M:%S %Z')}\n")
            sys.stdout.write(f"المتبقي  : {fmt_hms(rem)}\n")
            # شريط تقدّم بسيط
            total = max(1, int((end_dt - (end_dt - timedelta(hours=12))).total_seconds()))  # مرجع 12h إذا لا نعرف
            pct = 0 if rem<=0 else max(0, min(100, int(100 - (rem/total)*100))) if total>0 else 0
            bar_len = 40
            fill = int(bar_len * pct/100)
            bar = "█"*fill + " "*(bar_len-fill)
            sys.stdout.write(f"[{bar}] {pct:3d}%\n")
            sys.stdout.flush()
            if rem <= 0:
                sys.stdout.write("\nانتهى الحظر وفق الوقت المحدد. غيّر كلمة المرور وفعّل 2FA قبل المحاولة.\n")
                sys.stdout.write("\a")
                sys.stdout.flush()
                break
            time.sleep(1)
    except KeyboardInterrupt:
        sys.stdout.write("\nتم الإنهاء بواسطة المستخدم.\n")

def main():
    p = argparse.ArgumentParser(description="عداد تنازلي لانتهاء الحظر")
    p.add_argument("--user", required=True, help="اسم المستخدم")
    p.add_argument("--tz", default="Asia/Kuwait", help="المنطقة الزمنية. افتراضي Asia/Kuwait")
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--end", help="وقت الانتهاء بصيغة YYYY-MM-DD HH:MM[:SS]")
    g.add_argument("--start", help="وقت بداية الحظر بصيغة YYYY-MM-DD HH:MM[:SS] (يستخدم مع --hours)")
    p.add_argument("--hours", type=float, help="مدة الحظر بالساعات عند استخدام --start")
    args = p.parse_args()

    try:
        tz = ZoneInfo(args.tz)
    except Exception:
        print("منطقة زمنية غير صحيحة.", file=sys.stderr); sys.exit(1)

    if args.end:
        end_dt = parse_dt(tz, args.end)
    else:
        if args.hours is None:
            print("يجب تحديد --hours مع --start", file=sys.stderr); sys.exit(1)
        start_dt = parse_dt(tz, args.start)
        end_dt = start_dt + timedelta(hours=args.hours)

    draw(args.user, end_dt, tz)

if __name__ == "__main__":
    main()
