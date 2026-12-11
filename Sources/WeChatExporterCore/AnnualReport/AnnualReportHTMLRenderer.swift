import Foundation

/// Renders an `AnnualReport` into one self-contained, offline HTML page (no network requests).
/// All chat-derived text is embedded as JSON and HTML-escaped by the page before it is shown.
public enum AnnualReportHTMLRenderer {
    public struct Output: Sendable {
        public let htmlURL: URL
        public let jsonURL: URL
    }

    public static func render(_ report: AnnualReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(report)
        var json = String(decoding: data, as: UTF8.self)
        // Safe to embed in <script>: no "<" can open a tag or comment, and line separators are escaped.
        json = json
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return template
            .replacingOccurrences(of: "__YEAR__", with: String(report.year))
            .replacingOccurrences(of: "__REPORT_JSON__", with: json)
    }

    /// Writes `annual_report_<year>.html` and `annual_report_<year>.json` into `directory`.
    @discardableResult
    public static func write(_ report: AnnualReport, to directory: URL) throws -> Output {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let html = directory.appendingPathComponent("annual_report_\(report.year).html")
        let json = directory.appendingPathComponent("annual_report_\(report.year).json")
        try render(report).write(to: html, atomically: true, encoding: .utf8)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(report).write(to: json, options: .atomic)
        return Output(htmlURL: html, jsonURL: json)
    }

    // MARK: - Template

    static let template = #"""
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>__YEAR__ 微信年度报告</title>
<style>
/* VOICE  occasion, warm and a little playful: a year told one chapter per screen
   IDEA   the year as a chat: chapters are scenes, quotes are real message bubbles, words drift past like a feed
   PICTURE a scroll-driven calendar that inks itself day by day as you scroll, plus a 24-hour dial
   COLOUR each chapter owns one flat colour: pine, WeChat green, paper, night; seal red only for records
   TYPE   Songti Black for Chinese display, SF heavy for huge numerals, PingFang for text
   MOTION parallax layers (outlined numerals, floating bubbles, drifting word rows) and one sticky calendar scene */
:root{--pine:#0a2e22;--pine2:#0f3d2d;--green:#07c160;--green2:#05a050;--paper:#f4efe4;--paper2:#e6f1e6;--ink:#141414;--night:#101418;--amber:#ffb547;--seal:#e5483a;--cream:#f4efe4}
*{box-sizing:border-box;min-width:0;margin:0;padding:0}
body{background:var(--pine);color:var(--ink);font:16px/1.6 -apple-system,BlinkMacSystemFont,"PingFang SC","Hiragino Sans GB","Microsoft YaHei",sans-serif;overflow-x:clip;-webkit-font-smoothing:antialiased}
.serif{font-family:"Songti SC","STSong","Noto Serif SC","Source Han Serif SC","Noto Serif CJK SC","SimSun",serif;font-weight:900}
.big{font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display","Helvetica Neue",Arial,sans-serif;font-weight:800;font-variant-numeric:tabular-nums;letter-spacing:-.04em;line-height:.9}
.num{font-variant-numeric:tabular-nums;white-space:nowrap}
section{position:relative;overflow:hidden;min-height:100svh;padding:clamp(72px,10vh,120px) max(6vw,20px);display:flex;flex-direction:column;justify-content:center}
.wrap{position:relative;z-index:2;width:100%;max-width:1200px;margin:0 auto}
.layer{position:absolute;z-index:1;pointer-events:none;will-change:transform}
.ghost{font-size:clamp(200px,36vw,540px);color:transparent;-webkit-text-stroke:2px currentColor;white-space:nowrap}
.kick{font-size:15px;font-weight:600;opacity:.7;margin-bottom:14px}
h2{font-size:clamp(30px,5vw,60px);line-height:1.15;margin-bottom:24px}
.sub{font-size:clamp(16px,1.7vw,20px);max-width:32em;opacity:.85}
#bar{position:fixed;top:0;left:0;height:3px;width:100%;background:var(--green);transform-origin:0 50%;transform:scaleX(0);z-index:9}
/* chat bubbles */
.bub{position:relative;display:inline-block;padding:10px 14px;border-radius:12px;background:#fff;color:var(--ink);font-size:15px;line-height:1.5;max-width:min(26em,100%);text-align:left}
.bub::before{content:"";position:absolute;top:13px;left:-6px;border:6px solid transparent;border-left:0;border-right-color:#fff}
.bub.me{background:#95ec69}
.bub.me::before{left:auto;right:-6px;border:6px solid transparent;border-right:0;border-left-color:#95ec69}
.bub small{display:block;font-size:12px;opacity:.55;margin-top:2px}
.fb{font-size:clamp(14px,1.5vw,18px);font-weight:600;box-shadow:0 8px 24px rgba(0,0,0,.18)}
/* 1 cover */
.cover{background:var(--pine);color:var(--cream)}
.cover .ghost{right:-4vw;bottom:-6vh;color:var(--green);opacity:.4}
.cover h1{font-size:clamp(48px,9vw,128px);line-height:1.05;margin:10px 0 24px}
.cover h1 em{font-style:normal;color:var(--green)}
.cover .who{font-size:clamp(18px,2vw,24px);opacity:.8}
.hint{margin-top:48px;font-size:14px;opacity:.6;display:flex;align-items:center;gap:10px}
.hint::after{content:"";width:1px;height:36px;background:currentColor;transform-origin:top;animation:drip 2s ease-in-out infinite}
@keyframes drip{50%{transform:scaleY(.35)}}
/* 2 numbers */
.count{background:var(--green);color:var(--pine)}
.count .ghost{left:-3vw;top:2vh;color:var(--pine);opacity:.14}
.count .hero{font-size:clamp(120px,24vw,320px);display:block;margin:6px 0 10px}
.count .unit{font-size:clamp(22px,3vw,36px);font-weight:800}
.chips{display:flex;flex-wrap:wrap;gap:10px;margin-top:28px}
.chip{background:var(--pine);color:var(--cream);border-radius:999px;padding:8px 16px;font-size:15px}
.chip b{color:var(--green);font-weight:700;margin-right:4px}
/* 3 calendar scene */
.scene{background:var(--paper);padding:0;display:block;min-height:0;height:260vh;overflow:visible}
.stick{position:sticky;top:0;min-height:100svh;display:flex;flex-direction:column;justify-content:center;padding:64px max(6vw,20px);overflow:hidden}
.cal{--p:1;display:grid;grid-template-columns:2.6em repeat(31,minmax(0,1fr)) 3.6em;gap:4px;align-items:center;margin-top:18px}
.cal .m{font-size:13px;opacity:.55;white-space:nowrap}
.cal .t{font-size:13px;text-align:right;white-space:nowrap;opacity:.7}
.cal i{display:block;aspect-ratio:1;border-radius:3px;background:#e1dccf;opacity:clamp(.15,calc(var(--p) * 420 - var(--n) + 1),1);transform:scale(clamp(.55,calc(.55 + (var(--p) * 420 - var(--n)) * .45),1))}
.cal i.l1{background:#bfe5c9}.cal i.l2{background:#7fd39a}.cal i.l3{background:#30b867}.cal i.l4{background:var(--green2)}
.cal i.run{box-shadow:inset 0 -3px 0 var(--seal)}
.cal i.hot{background:var(--seal)}
.readout{display:flex;flex-wrap:wrap;gap:8px 32px;margin-top:22px;font-size:15px}
.readout b{font-size:clamp(22px,2.6vw,30px);font-weight:800;margin-right:6px}
.readout .r b{color:var(--seal)}
/* 4 time */
.time{background:var(--night);color:var(--cream)}
.time .ghost{left:-2vw;bottom:-6vh;color:var(--amber);opacity:.16}
.time h2{font-size:clamp(30px,4.4vw,56px)}
.time h2 em{font-style:normal;color:var(--amber)}
.tgrid{display:grid;grid-template-columns:minmax(0,1.15fr) minmax(0,.85fr);gap:40px 64px;align-items:center}
.dial{width:100%;max-width:440px;margin:0 auto;display:block}
.week{display:grid;grid-template-columns:repeat(7,minmax(0,1fr));gap:8px;align-items:end;height:110px;margin-top:32px}
.week div{background:rgba(244,239,228,.22);border-radius:4px 4px 0 0;position:relative}
.week div.top{background:var(--amber)}
.week span{position:absolute;top:100%;left:0;right:0;text-align:center;font-size:12px;opacity:.6;padding-top:6px}
.night{margin-top:56px}
.night .meta{font-size:14px;opacity:.65;margin-bottom:10px}
/* 5 people */
.person{background:var(--paper);color:var(--ink)}
.person.alt{background:var(--paper2)}
.person .ghost{right:-2vw;top:0;color:var(--green2);opacity:.16}
.pgrid{display:grid;grid-template-columns:minmax(0,.9fr) minmax(0,1.1fr);gap:40px 64px;align-items:center}
.pname{font-size:clamp(44px,7vw,96px);line-height:1.05;overflow-wrap:anywhere}
.stats{margin-top:22px;font-size:17px;line-height:2}
.stats b{font-size:1.35em;font-weight:800}
.split{display:flex;height:10px;border-radius:5px;overflow:hidden;margin-top:18px;background:rgba(0,0,0,.1)}
.split span{background:var(--green)}
.splitl{display:flex;justify-content:space-between;font-size:13px;margin-top:6px;opacity:.7}
.spark{display:flex;align-items:flex-end;gap:3px;height:56px;margin-top:22px}
.spark span{flex:1;background:var(--green2);opacity:.75;border-radius:2px 2px 0 0}
.spx{display:flex;justify-content:space-between;font-size:12px;opacity:.5;margin-top:4px}
.thread{background:#ededed;border-radius:18px;padding:22px 18px;display:flex;flex-direction:column;gap:12px;box-shadow:0 24px 60px rgba(10,46,34,.14)}
.pill{align-self:center;font-size:12px;color:#888;background:rgba(0,0,0,.05);border-radius:4px;padding:2px 8px}
.msg{display:flex;gap:10px;align-items:flex-start}
.msg.me{flex-direction:row-reverse}
.av{flex:none;width:38px;height:38px;border-radius:6px;background:var(--pine2);color:var(--cream);display:grid;place-items:center;font-size:16px;font-weight:600}
.msg.me .av{background:var(--green2)}
.tags{font-size:13px;color:#5b6b60;padding:0 48px}
.msg.me+.tags{text-align:right}
.ai{font-size:13px;color:#555;padding:0 48px;font-style:italic}
.rest{background:var(--paper2);color:var(--ink);min-height:0}
.rgrid{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:20px}
.card{background:#fff;border-radius:16px;padding:22px}
.card .serif{font-size:26px}
.card .s{font-size:14px;opacity:.7;margin-top:6px}
.card .k{font-size:14px;margin-top:12px;color:#3d5a47}
/* 6 groups */
.groups{background:var(--pine);color:var(--cream)}
.groups .ghost{left:-3vw;top:4vh;color:var(--green);opacity:.16}
.g{display:grid;grid-template-columns:minmax(0,.85fr) minmax(0,1.15fr);gap:28px 56px;padding:40px 0;border-top:1px solid rgba(244,239,228,.18)}
.g:first-of-type{border-top:0}
.g .serif{font-size:clamp(28px,4vw,46px);line-height:1.15}
.g .s{font-size:15px;opacity:.85;margin-top:10px;line-height:1.9}
.g .s b{color:var(--green);font-size:1.25em}
.sp{display:grid;grid-template-columns:minmax(0,6em) minmax(0,1fr) auto;gap:6px 10px;align-items:center;font-size:14px;margin-top:18px}
.sp i{display:block;height:8px;border-radius:4px;background:rgba(244,239,228,.3)}
.sp i.me{background:var(--green)}
.sp .n{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.sp .n.me{color:var(--green);font-weight:700}
.gq{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:16px}
.gq>div{background:rgba(244,239,228,.07);border-radius:12px;padding:14px}
.gq h4{font-size:12px;font-weight:500;opacity:.6;margin-bottom:6px}
.gq .w{font-size:15px;font-weight:700;color:var(--green);margin-bottom:8px}
.gq .bub{font-size:13px}
/* 7 words */
.words{background:var(--green);color:var(--pine);padding-left:0;padding-right:0}
.words .wrap{padding:0 max(6vw,20px)}
.top3{display:flex;flex-wrap:wrap;align-items:baseline;gap:8px 18px;margin:8px 0 36px}
.top3 .serif{font-size:clamp(56px,10vw,140px);line-height:1}
.top3 small{font-size:15px;font-weight:600;opacity:.7;margin-right:18px}
.row{position:relative;z-index:2;white-space:nowrap;font-size:clamp(26px,4vw,48px);font-weight:800;line-height:1.5;will-change:transform}
.row span{margin-right:.9em}
.row span:nth-child(3n+2){color:var(--cream)}
.row span:nth-child(4n+3){color:transparent;-webkit-text-stroke:1.5px var(--pine)}
.words .note{font-size:14px;opacity:.75;margin-top:28px}
/* 8 findings */
.finds{background:var(--paper);color:var(--ink)}
.finds ol{list-style:none;counter-reset:f}
.finds li{counter-increment:f;display:grid;grid-template-columns:2.2em minmax(0,1fr);gap:20px;align-items:baseline;padding:22px 0;border-top:2px solid var(--ink);font-size:clamp(19px,2.2vw,26px);line-height:1.55}
.finds li::before{content:"0" counter(f);font:800 clamp(28px,4vw,48px)/1 -apple-system,BlinkMacSystemFont,sans-serif;color:var(--green2)}
.recs{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:18px;margin-top:56px}
.rec{background:#fff;border-radius:16px;padding:20px}
.rec h4{font-size:13px;font-weight:600;color:var(--seal);margin-bottom:8px}
.rec p{font-size:16px;line-height:1.6}
/* 9 end */
.end{background:var(--pine);color:var(--cream)}
.end .ghost{right:-4vw;top:8vh;color:var(--green);opacity:.25}
.end .serif{font-size:clamp(40px,7vw,96px);line-height:1.12}
.end .line{font-size:clamp(17px,1.8vw,21px);margin-top:24px;opacity:.85}
.foot{font-size:13px;opacity:.55;margin-top:64px;max-width:48em;line-height:1.8}
@media(max-width:900px){.tgrid,.pgrid,.g{grid-template-columns:minmax(0,1fr)}.rgrid,.recs{grid-template-columns:minmax(0,1fr)}.cal{gap:2px;grid-template-columns:2.2em repeat(31,minmax(0,1fr)) 3em}}
@media(max-width:560px){.cal{gap:1px}.cal .m,.cal .t{font-size:11px}.gq{grid-template-columns:minmax(0,1fr)}.tags,.ai{padding:0 4px}.thread{padding:16px 12px}.stick{padding:56px 16px}.fb{font-size:13px}.cover .mid{display:none}}
@media(prefers-reduced-motion:reduce){[data-speed],.row{transform:none!important}.hint::after{animation:none}.scene{height:auto}.stick{position:relative}}
@media print{.scene{height:auto}.stick{position:relative}.layer{display:none}}
</style>
</head>
<body>
<div id="bar"></div>
<main id="book"></main>
<script id="report-data" type="application/json">__REPORT_JSON__</script>
<script>
{
const R = JSON.parse(document.getElementById('report-data').textContent);
const T = R.totals;
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const fmt = n => Number(n || 0).toLocaleString('zh-CN');
const md = s => { if (!s) return ''; const p = s.split('-'); return (+p[1]) + ' 月 ' + (+p[2]) + ' 日'; };
const cn = y => String(y).replace(/\d/g, d => '〇一二三四五六七八九'[d]);
const dur = s => s == null ? null : s < 60 ? '不到 1 分钟' : s < 3600 ? Math.round(s / 60) + ' 分钟' : (s / 3600).toFixed(1) + ' 小时';
const pct = (a, b) => b > 0 ? a * 100 / b : 0;
const initial = s => esc(Array.from(String(s || '?').replace(/^.*[-－·]/, '') || '?')[0]);
const me = R.ownerName === '我' ? '我' : R.ownerName;
const WX = {'微笑':'🙂','撇嘴':'😕','色':'😍','发呆':'😳','得意':'😎','流泪':'😢','害羞':'😊','睡':'😴','大哭':'😭','尴尬':'😅','发怒':'😡','调皮':'😜','呲牙':'😁','惊讶':'😮','难过':'😞','偷笑':'🤭','愉快':'😊','白眼':'🙄','困':'🥱','憨笑':'😄','疑问':'❓','嘘':'🤫','晕':'😵','再见':'👋','擦汗':'😓','鼓掌':'👏','坏笑':'😏','委屈':'🥺','亲亲':'😘','笑脸':'😄','破涕为笑':'😂','无语':'😑','捂脸':'🤦','奸笑':'😏','机智':'🤓','耶':'✌️','吃瓜':'🍉','加油':'💪','汗':'😓','天啊':'😱','旺柴':'🐶','好的':'👌','让我看看':'👀','叹气':'😮‍💨','苦涩':'😖','裂开':'💔','合十':'🙏','强':'👍','弱':'👎','握手':'🤝','胜利':'✌️','抱拳':'🙏','OK':'👌','爱心':'❤️','拥抱':'🤗','玫瑰':'🌹','月亮':'🌙','蛋糕':'🎂','礼物':'🎁','红包':'🧧','福':'🧧','烟花':'🎆','庆祝':'🎉','啤酒':'🍺','咖啡':'☕'};
const face = l => { const m = /^\[(.+)\]$/.exec(l); return m && WX[m[1]] ? WX[m[1]] : l; };
const ghost = (text, speed) => '<div class="layer ghost big" data-speed="' + speed + '">' + esc(text) + '</div>';
const out = [];
document.title = (R.ownerName === '我' ? '' : R.ownerName + '的') + R.year + ' 微信年度报告';

/* 1 Cover: floating bubbles carry this year's own words */
{
  const words = R.keywords.slice(0, 7).map(w => w.term);
  const spots = [['5%', '8%', -.7, ''], ['62%', '9%', .5, 'me'], ['80%', '26%', -1, ''], ['68%', '44%', .9, 'me'], ['44%', '86%', -.5, ''], ['86%', '58%', 1.2, 'me'], ['12%', '88%', .35, '']];
  const bubs = words.map((w, i) => { const s = spots[i]; return '<div class="layer' + (i === 3 || i === 5 || i === 2 ? ' mid' : '') + '" data-speed="' + s[2] + '" style="left:' + s[0] + ';top:' + s[1] + '"><span class="bub fb ' + s[3] + '">' + esc(w) + '</span></div>'; }).join('');
  out.push('<section class="cover">' + ghost(R.year, .6) + bubs
    + '<div class="wrap"><div class="who">' + esc(me === '我' ? '你的' : me + ' 的') + '</div>'
    + '<h1 class="serif">' + cn(R.year) + '<br>微信<em>年度报告</em></h1>'
    + '<p class="sub">' + fmt(T.activeConversations) + ' 个聊天，' + fmt(T.totalMessages) + ' 条消息，' + fmt(T.activeDays) + ' 天。往下翻，是你这一年说过的话。</p>'
    + '<div class="hint">向下滑动</div></div></section>');
}

/* 2 The headline number */
{
  const media = [[T.imagesSent, '张图片'], [T.voicesSent, '条语音'], [T.stickersSent, '个表情包'], [T.linksShared, '个链接'], [T.filesShared, '个文件'], [T.redPackets, '个红包']].filter(x => x[0] > 0);
  out.push('<section class="count">' + ghost(fmt(T.sentMessages), .5)
    + '<div class="wrap"><div class="kick">' + R.year + ' 年，你一共发出了</div>'
    + '<span class="big hero num">' + fmt(T.sentMessages) + '</span><div class="unit">条消息</div>'
    + '<p class="sub" style="margin-top:22px">打了 <b>' + fmt(T.textCharsSent) + '</b> 个字，收到别人 <b>' + fmt(T.receivedMessages) + '</b> 条消息。</p>'
    + '<div class="chips">' + media.map(x => '<span class="chip"><b class="num">' + fmt(x[0]) + '</b>' + x[1] + '</span>').join('') + '</div></div></section>');
}

/* 3 Scroll-driven calendar */
{
  const d = R.daily, nz = d.filter(v => v > 0).sort((a, b) => a - b);
  const q = p => nz.length ? nz[Math.min(nz.length - 1, Math.floor(nz.length * p))] : 0;
  const t1 = q(.3), t2 = q(.6), t3 = q(.88);
  const runA = T.longestStreakStart, runB = T.longestStreakEnd, hot = R.busiestDay ? R.busiestDay.date : null;
  const pad = n => String(n).padStart(2, '0');
  let cal = '', idx = 0;
  for (let m = 0; m < 12; m++) {
    const days = new Date(R.year, m + 1, 0).getDate();
    cal += '<span class="m">' + (m + 1) + ' 月</span>';
    for (let day = 1; day <= 31; day++) {
      if (day > days) { cal += '<span></span>'; continue; }
      const v = d[idx], ds = R.year + '-' + pad(m + 1) + '-' + pad(day);
      let c = v === 0 ? '' : v <= t1 ? 'l1' : v <= t2 ? 'l2' : v <= t3 ? 'l3' : 'l4';
      if (runA && ds >= runA && ds <= runB) c += ' run';
      if (ds === hot) c = 'hot';
      cal += '<i class="' + c + '" style="--n:' + idx + '" title="' + (m + 1) + ' 月 ' + day + ' 日：' + v + ' 条"></i>';
      idx++;
    }
    cal += '<span class="t num">' + fmt(R.monthly[m]) + '</span>';
  }
  out.push('<section class="scene" id="scene"><div class="stick"><div class="wrap">'
    + '<div class="kick">一年 ' + d.length + ' 天</div><h2 class="serif">' + fmt(T.activeDays) + ' 天，都有你在说话</h2>'
    + '<div class="cal" id="cal" role="img" aria-label="' + R.year + ' 年每天的消息量">' + cal + '</div>'
    + '<div class="readout"><span><b class="num" id="ro-date">12 月 31 日</b>累计 <span class="num" id="ro-sum">' + fmt(T.totalMessages) + '</span> 条</span>'
    + (T.longestStreakDays > 1 ? '<span class="r"><b class="num">' + T.longestStreakDays + ' 天</b>最长连续，' + md(runA) + ' 到 ' + md(runB) + '</span>' : '')
    + (R.busiestDay ? '<span class="r"><b class="num">' + fmt(R.busiestDay.count) + ' 条</b>最忙的 ' + md(R.busiestDay.date) + (R.busiestDay.topConversation ? '，' + fmt(R.busiestDay.topConversationCount) + ' 条在「' + esc(R.busiestDay.topConversation) + '」' : '') + '</span>' : '')
    + '</div></div></div></section>');
}

/* 4 Time of day */
{
  const h = R.hourly, hmax = Math.max(1, ...h), hp = h.indexOf(Math.max(...h));
  let svg = '<svg class="dial" viewBox="-210 -210 420 420" role="img" aria-label="24 小时分布">';
  h.forEach((v, i) => {
    const a = i / 24 * Math.PI * 2 - Math.PI / 2, r0 = 78, r1 = r0 + 8 + v / hmax * 112;
    svg += '<line x1="' + (Math.cos(a) * r0).toFixed(1) + '" y1="' + (Math.sin(a) * r0).toFixed(1) + '" x2="' + (Math.cos(a) * r1).toFixed(1) + '" y2="' + (Math.sin(a) * r1).toFixed(1) + '" stroke="' + (i === hp ? '#ffb547' : 'rgba(244,239,228,.35)') + '" stroke-width="11" stroke-linecap="round"><title>' + i + ' 点：' + v + ' 条</title></line>';
  });
  [0, 6, 12, 18].forEach(i => { const a = i / 24 * Math.PI * 2 - Math.PI / 2; svg += '<text x="' + (Math.cos(a) * 56).toFixed(1) + '" y="' + (Math.sin(a) * 56 + 5).toFixed(1) + '" fill="rgba(244,239,228,.55)" font-size="14" text-anchor="middle">' + i + '</text>'; });
  svg += '<text x="0" y="10" fill="#ffb547" font-size="30" font-weight="800" text-anchor="middle">' + hp + ':00</text></svg>';
  const wd = ['一', '二', '三', '四', '五', '六', '日'], wmax = Math.max(1, ...R.weekday), wp = R.weekday.indexOf(Math.max(...R.weekday));
  const week = R.weekday.map((v, i) => '<div' + (i === wp ? ' class="top"' : '') + ' style="height:' + Math.max(3, v / wmax * 100).toFixed(1) + '%" title="周' + wd[i] + '：' + v + ' 条"><span>周' + wd[i] + '</span></div>').join('');
  const n = R.latestNight;
  const night = n ? '<div class="night"><div class="meta">最晚的一次，' + md(n.date) + ' 凌晨 ' + n.time + '，在「' + esc(n.conversation) + '」</div><span class="bub me">' + esc(n.text) + '</span></div>' : '';
  out.push('<section class="time">' + ghost(hp + ':00', -.5)
    + '<div class="wrap"><div class="tgrid"><div><div class="kick">你的作息</div><h2 class="serif">你最常在 <em>' + hp + ' 点</em>发消息</h2>'
    + '<p class="sub">一周里周' + wd[wp] + '最忙。' + (T.lateNightSent > 0 ? '有 ' + fmt(T.lateNightSent) + ' 条消息是凌晨 0 点到 5 点发出的。' : '') + '</p>'
    + '<div class="week">' + week + '</div>' + night + '</div>'
    + '<div data-speed="-.25">' + svg + '</div></div></div></section>');
}

/* 5 People: each quarter as a real message */
function thread(c) {
  return '<div class="thread">' + c.quarters.map(q => {
    const quote = q.quote, mine = quote && quote.sender === '我';
    let s = '<span class="pill">' + esc(q.label) + ' · ' + fmt(q.messageCount) + ' 条</span>';
    if (q.summary) s += '<div class="ai">' + esc(q.summary) + '</div>';
    if (quote) s += '<div class="msg' + (mine ? ' me' : '') + '"><div class="av">' + (mine ? esc(Array.from(me).pop()) : initial(quote.sender)) + '</div><span class="bub' + (mine ? ' me' : '') + '">' + esc(quote.text) + '<small>' + md(quote.date) + ' ' + esc(quote.time) + '</small></span></div>';
    if (q.keywords.length) s += '<div class="tags">' + q.keywords.map(k => '#' + esc(k)).join('  ') + '</div>';
    return s;
  }).join('') + '</div>';
}
function spark(c) {
  const mx = Math.max(1, ...c.monthly);
  return '<div class="spark">' + c.monthly.map((v, i) => '<span style="height:' + Math.max(3, v / mx * 100).toFixed(1) + '%" title="' + (i + 1) + ' 月：' + v + ' 条"></span>').join('') + '</div><div class="spx"><span>1 月</span><span>12 月</span></div>';
}
R.topContacts.slice(0, 3).forEach((c, i) => {
  const mine = dur(c.myReplySeconds), theirs = dur(c.theirReplySeconds);
  out.push('<section class="person' + (i % 2 ? ' alt' : '') + '">' + ghost('No.' + (i + 1), .45)
    + '<div class="wrap"><div class="pgrid"><div>'
    + '<div class="kick">' + (i === 0 ? '今年和你说话最多的人' : '第 ' + (i + 1) + ' 位') + '</div>'
    + '<div class="pname serif">' + esc(c.name) + '</div>'
    + '<div class="stats"><b class="num">' + fmt(c.messageCount) + '</b> 条消息，聊了 <b class="num">' + fmt(c.activeDays) + '</b> 天<br>'
    + (c.conversations > 0 ? fmt(c.conversations) + ' 次聊天，<b class="num">' + fmt(c.conversationsStartedByMe) + '</b> 次是你先开口<br>' : '')
    + (mine && theirs ? '你回 TA 一般 ' + mine + '，TA 回你 ' + theirs : '') + '</div>'
    + '<div class="split"><span style="width:' + pct(c.sentByMe, c.messageCount).toFixed(1) + '%"></span></div>'
    + '<div class="splitl"><span>你 ' + fmt(c.sentByMe) + '</span><span>TA ' + fmt(c.receivedCount) + '</span></div>'
    + spark(c) + '</div>'
    + '<div data-speed="-.15">' + thread(c) + '</div></div></div></section>');
});
if (R.topContacts.length > 3) {
  out.push('<section class="rest"><div class="wrap"><div class="kick">还有这些人</div><h2 class="serif">也常常出现在你的聊天列表里</h2><div class="rgrid">'
    + R.topContacts.slice(3).map(c => '<div class="card"><div class="serif">' + esc(c.name) + '</div><div class="s num">' + fmt(c.messageCount) + ' 条 · ' + fmt(c.activeDays) + ' 天 · ' + c.peakMonth + ' 月最多</div><div class="k">' + c.keywords.slice(0, 5).map(k => '#' + esc(k)).join('  ') + '</div></div>').join('')
    + '</div></div></section>');
}

/* 6 Groups */
if (R.topGroups.length) {
  const blocks = R.topGroups.map((g, i) => {
    const mx = Math.max(1, ...g.topSpeakers.map(s => s.count));
    const sp = g.topSpeakers.map(s => { const m = s.label === '我'; return '<span class="n' + (m ? ' me' : '') + '">' + esc(s.label) + '</span><i' + (m ? ' class="me"' : '') + ' style="width:' + (s.count / mx * 100).toFixed(1) + '%"></i><span class="num">' + fmt(s.count) + '</span>'; }).join('');
    const qs = g.quarters.map(q => '<div><h4>' + esc(q.label) + ' · ' + fmt(q.messageCount) + ' 条</h4><div class="w">' + q.keywords.slice(0, 3).map(esc).join(' / ') + '</div>'
      + (q.quote ? '<span class="bub' + (q.quote.sender === '我' ? ' me' : '') + '">' + esc(q.quote.text) + '<small>' + esc(q.quote.sender) + ' · ' + md(q.quote.date) + '</small></span>' : '') + '</div>').join('');
    return '<div class="g"><div><div class="kick">第 ' + (i + 1) + ' 个群</div><div class="serif">' + esc(g.name) + '</div>'
      + '<div class="s">' + fmt(g.messageCount) + ' 条消息，' + fmt(g.memberCount) + ' 人<br>'
      + (g.myRank > 0 ? '你发了 <b class="num">' + fmt(g.sentByMe) + '</b> 条，群里排第 <b>' + g.myRank + '</b>' : '你今年没在这里说话') + '</div>'
      + '<div class="sp">' + sp + '</div></div><div class="gq">' + qs + '</div></div>';
  }).join('');
  out.push('<section class="groups">' + ghost('群聊', .35)
    + '<div class="wrap"><div class="kick">你的群</div><h2 class="serif">「' + esc(R.topGroups[0].name) + '」是你最常说话的群</h2>' + blocks + '</div></section>');
}

/* 7 Words drifting past */
if (R.keywords.length) {
  const k = R.keywords;
  const top = k.slice(0, 3).map(w => '<span class="serif">' + esc(w.term) + '</span><small class="num">' + fmt(w.count) + ' 次</small>').join('');
  const rest = k.slice(3).map(w => w.term);
  const rows = [0, 1, 2].map(r => {
    const part = rest.filter((_, i) => i % 3 === r);
    const line = (part.length ? part : k.map(w => w.term)).map(t => '<span>' + esc(t) + '</span>').join('');
    return '<div class="row" data-drift="' + ((r % 2 ? 1 : -1) * (1.4 + r * .3)).toFixed(1) + '">' + line.repeat(4) + '</div>';
  }).join('');
  out.push('<section class="words"><div class="wrap"><div class="kick">年度关键词</div><h2 class="serif">今年你最常说的词</h2><div class="top3">' + top + '</div></div>'
    + rows + '<div class="wrap"><p class="note">只统计你发出的文字，去掉了“好的”“哈哈”这类口头禅；只在少数聊天里反复出现的词会排得更靠前。</p></div></section>');
}

/* 8 Findings and records */
{
  const recs = [];
  if (R.firstMessage) recs.push(['今年第一条', md(R.firstMessage.date) + ' ' + R.firstMessage.time + ' 发给「' + esc(R.firstMessage.conversation) + '」：' + esc(R.firstMessage.text)]);
  if (R.busiestDay) recs.push(['最忙的一天', md(R.busiestDay.date) + '，一天 ' + fmt(R.busiestDay.count) + ' 条消息']);
  if (R.emojis.length) recs.push(['最常用的表情', R.emojis.slice(0, 3).map(e => esc(face(e.label)) + ' ' + fmt(e.count) + ' 次').join('　')]);
  out.push('<section class="finds"><div class="wrap"><div class="kick">从数字里看到的</div><h2 class="serif">这一年的几个小发现</h2>'
    + (R.observations.length ? '<ol>' + R.observations.map(o => '<li>' + esc(o) + '</li>').join('') + '</ol>' : '<p class="sub">今年的数据里没有特别突出的规律。</p>')
    + '<div class="recs">' + recs.map(r => '<div class="rec"><h4>' + r[0] + '</h4><p>' + r[1] + '</p></div>').join('') + '</div></div></section>');
}

/* 9 End */
{
  const top = R.topContacts[0];
  out.push('<section class="end">' + ghost(R.year, -.4)
    + '<div class="wrap"><div class="serif">' + cn(R.year) + '<br>谢谢每一位<br>回你消息的人</div>'
    + '<p class="line">' + fmt(T.totalMessages) + ' 条消息，' + fmt(T.activeConversations) + ' 个聊天' + (top ? '，聊得最多的是「' + esc(top.name) + '」' : '') + '。</p>'
    + '<p class="foot">生成于 ' + esc(R.generatedAt) + '，全程在你的电脑上完成，聊天内容没有上传。所有数字和气泡里的原话都直接取自聊天记录，没有改写'
    + (R.summaryEngine === '关键词与原话' ? '。' : '；斜体的季度小结由 ' + esc(R.summaryEngine) + ' 根据原文生成，可能有遗漏。')
    + '统计范围是' + [R.includesPrivateChats ? '私聊' : null, R.includesGroups ? '群聊' : null].filter(Boolean).join('和') + '，不含系统消息和撤回提示。</p></div></section>');
}

document.getElementById('book').innerHTML = out.join('');

/* Motion: parallax layers, drifting word rows, the calendar scene and the progress bar */
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
const bar = document.getElementById('bar');
const layers = [...document.querySelectorAll('[data-speed]')].map(el => ({el, sec: el.closest('section'), s: +el.dataset.speed}));
const rows = [...document.querySelectorAll('[data-drift]')].map(el => ({el, sec: el.closest('section'), s: +el.dataset.drift}));
const scene = document.getElementById('scene'), cal = document.getElementById('cal');
const roDate = document.getElementById('ro-date'), roSum = document.getElementById('ro-sum');
const cum = []; R.daily.reduce((a, v, i) => (cum[i] = a + v), 0);
const dayLabel = i => { const dt = new Date(R.year, 0, 1 + i); return (dt.getMonth() + 1) + ' 月 ' + dt.getDate() + ' 日'; };
let ticking = false;
function frame() {
  ticking = false;
  const vh = innerHeight, doc = document.documentElement;
  bar.style.transform = 'scaleX(' + (scrollY / Math.max(1, doc.scrollHeight - vh)).toFixed(4) + ')';
  if (still) return;
  for (const l of layers) {
    const r = l.sec.getBoundingClientRect();
    if (r.bottom < -vh || r.top > vh * 2) continue;
    const p = (r.top + r.height / 2 - vh / 2) / vh;
    l.el.style.transform = 'translate3d(0,' + (p * l.s * 220).toFixed(1) + 'px,0)';
  }
  for (const w of rows) {
    const r = w.sec.getBoundingClientRect();
    const p = (r.top - vh) / (vh + r.height);
    w.el.style.transform = 'translate3d(' + ((w.s > 0 ? -20 : -80) + p * w.s * 40).toFixed(2) + '%,0,0)';
  }
  if (scene) {
    const r = scene.getBoundingClientRect();
    const p = Math.min(1, Math.max(0, -r.top / Math.max(1, r.height - vh) * 1.15));
    cal.style.setProperty('--p', p.toFixed(4));
    const i = Math.min(R.daily.length - 1, Math.max(0, Math.floor(p * 420) - 1));
    roDate.textContent = dayLabel(i);
    roSum.textContent = fmt(cum[i]);
  }
}
addEventListener('scroll', () => { if (!ticking) { ticking = true; requestAnimationFrame(frame); } }, {passive: true});
addEventListener('resize', frame);
frame();
}
</script>
</body>
</html>
"""#
}
