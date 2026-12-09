import re, sys
from reportlab.lib.pagesizes import letter
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.pdfbase.pdfmetrics import registerFontFamily
from reportlab.lib.colors import HexColor
from reportlab.lib.styles import ParagraphStyle
from reportlab.platypus import BaseDocTemplate, PageTemplate, Frame, Paragraph, Spacer, ListFlowable, ListItem, KeepTogether, Flowable, Table, TableStyle
D="/usr/share/fonts/truetype/dejavu/"
pdfmetrics.registerFont(TTFont("DV",D+"DejaVuSans.ttf")); pdfmetrics.registerFont(TTFont("DVB",D+"DejaVuSans-Bold.ttf")); pdfmetrics.registerFont(TTFont("DVM",D+"DejaVuSansMono.ttf"))
pdfmetrics.registerFont(TTFont("DVI",D+"DejaVuSans-Oblique.ttf")); pdfmetrics.registerFont(TTFont("DVBI",D+"DejaVuSans-BoldOblique.ttf"))
registerFontFamily("DV",normal="DV",bold="DVB",italic="DVI",boldItalic="DVBI")
INK=HexColor("#15171B"); YEL=HexColor("#FFE600"); GOLD=HexColor("#8A7A00"); BUL=HexColor("#C2AE00")
TXT=HexColor("#222326"); RULE=HexColor("#DDDDE1"); GREY=HexColor("#6E6E73"); CALL=HexColor("#FFF8CC"); CALLBAR=HexColor("#E0C800")
src,out,version,month=sys.argv[1:5]
lines=open(src,encoding="utf-8").read().split("\n")
W,H=letter; LM=RM=63; HEADER=142
body=ParagraphStyle("b",fontName="DV",fontSize=9.4,leading=13.8,textColor=TXT)
h2=ParagraphStyle("h2",fontName="DVB",fontSize=15.5,leading=19,textColor=INK,spaceBefore=16,spaceAfter=2)
h3=ParagraphStyle("h3",fontName="DVB",fontSize=9.4,leading=13,textColor=GOLD,spaceBefore=10,spaceAfter=3,keepWithNext=1)
li=ParagraphStyle("li",parent=body,spaceAfter=3)
cs=ParagraphStyle("c",parent=body)
small=ParagraphStyle("small",parent=body,fontSize=7.8,leading=11,textColor=GREY,spaceBefore=14)   # a <small>…</small> paragraph: a credit
class Rule(Flowable):
    def __init__(s): super().__init__(); s.height=8
    def wrap(s,aw,ah): s.width=aw; return aw,8
    def draw(s): s.canv.setStrokeColor(RULE); s.canv.setLineWidth(0.6); s.canv.line(0,5,s.width,5)
def inline(t):
    t=t.replace("&","&amp;").replace("<","&lt;").replace(">","&gt;")
    t=re.sub(r"\*\*(.+?)\*\*",r"<b>\1</b>",t)
    t=re.sub(r"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?!\w)",r"<i>\1</i>",t)
    t=re.sub(r"`(.+?)`",r'<font name="DVM" size="8.6">\1</font>',t)
    t=re.sub(r"\[([^\]]+)\]\([^)]+\)",r"\1",t)
    return t
story=[]; items=[]; kind=None; para=[]
def flushl():
    global items,kind
    if not items: return
    for n,b in items:
        if kind=="ul":
            f=ListFlowable([ListItem(Paragraph(inline(b),li),leftIndent=13,value="•")],bulletType="bullet",start="•",
              bulletFontName="DVB",bulletFontSize=7,bulletColor=BUL,leftIndent=13,bulletOffsetY=-1)
        else:
            f=ListFlowable([ListItem(Paragraph(inline(b),li),leftIndent=19,value=n)],bulletType="1",start=n,
              bulletFontName="DVB",bulletFontSize=8.6,bulletColor=BUL,leftIndent=19)
        story.append(f)
    story.append(Spacer(1,2)); items=[]; kind=None
def flushp():
    global para
    if para:
        t=" ".join(para); st=body
        if re.fullmatch(r"\*\*[^*]+\*\*[.:]?|\*\*[^*]+[.:]\*\*",t.strip()): st=ParagraphStyle("lead",parent=body,keepWithNext=1,spaceAfter=3)
        story.append(Paragraph(inline(t),st))
        if st is body: story.append(Spacer(1,6))
        para=[]
def callout(t):
    tb=Table([[Paragraph(inline(t),cs)]],colWidths=[W-LM-RM])
    tb.setStyle(TableStyle([("BACKGROUND",(0,0),(-1,-1),CALL),("LINEBEFORE",(0,0),(0,-1),3,CALLBAR),
        ("LEFTPADDING",(0,0),(-1,-1),11),("RIGHTPADDING",(0,0),(-1,-1),11),("TOPPADDING",(0,0),(-1,-1),8),("BOTTOMPADDING",(0,0),(-1,-1),9)]))
    story.append(Spacer(1,4)); story.append(tb); story.append(Spacer(1,10))
for l in lines:
    s=l.strip()
    if s.startswith("!["): continue                      # screenshots: omitted until 1.0
    m=re.fullmatch(r"<small>(.*)</small>",s)
    if m: flushp(); flushl(); story.append(Paragraph(inline(m.group(1)),small)); continue
    if l.startswith("## "): flushp(); flushl(); story.append(Paragraph(inline(l[3:]),h2)); story.append(Rule())
    elif l.startswith("### "): flushp(); flushl(); story.append(Paragraph(inline(l[4:]).upper(),h3))
    elif l.startswith("> "): flushp(); flushl(); callout(l[2:])
    elif re.match(r"\d+\. ",l):
        flushp(); n,t=l.split(". ",1)
        if kind!="ol": flushl(); kind="ol"
        items.append((int(n),t))
    elif l.startswith("- "):
        flushp()
        if kind!="ul": flushl(); kind="ul"
        items.append((0,l[2:]))
    elif l.startswith("  ") and items and s:
        n,t=items[-1]; items[-1]=(n,t+" "+s)
    elif not s:
        flushp()
        if kind=="ul": flushl()
    else:
        flushl(); para.append(s)
flushp(); flushl()
meta=f"Live stream sync and color management · Manifold {version} · {month}"
def foot(c):
    c.setFont("DV",7); c.setFillColor(GREY); c.drawString(57,38,f"Manifold {version} · Sync and Color Guide"); c.drawRightString(W-RM,38,str(c.getPageNumber()))
def first(c,doc):
    c.saveState(); c.setFillColor(INK); c.rect(0,H-HEADER,W,HEADER,stroke=0,fill=1)
    c.setFillColor(YEL); c.rect(0,H-HEADER-4,W,4,stroke=0,fill=1)
    c.setFillColor(HexColor("#9A9AA0")); c.setFont("DV",8); c.drawString(57,H-43,"GRAVITON.TOOLS  ·  USER GUIDE")
    c.setFont("DVB",30); c.setFillColor(HexColor("#FFFFFF")); c.drawString(57,H-87,"Manifold ")
    c.setFillColor(YEL); c.drawString(57+pdfmetrics.stringWidth("Manifold ","DVB",30),H-87,"0.9 Guide")
    c.setFillColor(HexColor("#C8C8CC")); c.setFont("DV",9.4); c.drawString(57,H-115,meta); foot(c); c.restoreState()
def later(c,doc):
    c.saveState(); c.setFillColor(YEL); c.rect(0,H-5,W,5,stroke=0,fill=1); foot(c); c.restoreState()
doc=BaseDocTemplate(out,pagesize=letter,title="Manifold 0.9 Sync and Color Guide",author="Graviton.tools")
f1=Frame(LM,60,W-LM-RM,H-HEADER-60-26,leftPadding=0,rightPadding=0); f2=Frame(LM,60,W-LM-RM,H-60-54,leftPadding=0,rightPadding=0)
doc.addPageTemplates([PageTemplate(id="first",frames=[f1],onPage=first,autoNextPageTemplate="later"),PageTemplate(id="later",frames=[f2],onPage=later)])
def hdr(f): return isinstance(f,Rule) or (isinstance(f,Paragraph) and f.style.name in ("h2","h3","lead"))
final=[]; i=0
while i<len(story):
    if hdr(story[i]):
        g=[]
        while i<len(story) and (hdr(story[i]) or isinstance(story[i],Spacer)): g.append(story[i]); i+=1
        if i<len(story): g.append(story[i]); i+=1
        final.append(KeepTogether(g))
    else: final.append(story[i]); i+=1
doc.build(final)
