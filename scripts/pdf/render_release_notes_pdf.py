import re, sys
from reportlab.lib.pagesizes import letter
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.lib.colors import HexColor
from reportlab.lib.styles import ParagraphStyle
from reportlab.platypus import BaseDocTemplate, PageTemplate, Frame, Paragraph, Spacer, ListFlowable, ListItem, KeepTogether, Flowable
from reportlab.lib.enums import TA_LEFT

D="/usr/share/fonts/truetype/dejavu/"
pdfmetrics.registerFont(TTFont("DV", D+"DejaVuSans.ttf"))
pdfmetrics.registerFont(TTFont("DVB", D+"DejaVuSans-Bold.ttf"))
pdfmetrics.registerFont(TTFont("DVM", D+"DejaVuSansMono.ttf"))
pdfmetrics.registerFont(TTFont("DVI", D+"DejaVuSans-Oblique.ttf"))
pdfmetrics.registerFont(TTFont("DVBI", D+"DejaVuSans-BoldOblique.ttf"))
from reportlab.pdfbase.pdfmetrics import registerFontFamily
registerFontFamily("DV", normal="DV", bold="DVB", italic="DVI", boldItalic="DVBI")

INK=HexColor("#15171B"); YEL=HexColor("#FFE600"); GOLD=HexColor("#8A7A00"); BUL=HexColor("#C2AE00")
TXT=HexColor("#222326"); RULE=HexColor("#DDDDE1"); GREY=HexColor("#6E6E73")

src, out = sys.argv[1], sys.argv[2]
lines=open(src,encoding="utf-8").read().split("\n")
title=lines[0].lstrip("# ").strip()            # "Manifold 0.9.5"
meta=re.sub(r"\*\*","",lines[2]).strip()       # Version line
app, ver = title.split(" ",1)
footer_label = re.search(r"Version (\S+ \(build \d+\))", meta).group(1)

W,H=letter; LM=63; RM=63; HEADER=142
body=ParagraphStyle("b",fontName="DV",fontSize=9.4,leading=13.6,textColor=TXT,alignment=TA_LEFT)
h2=ParagraphStyle("h2",fontName="DVB",fontSize=15.5,leading=19,textColor=INK,spaceBefore=16,spaceAfter=2,keepWithNext=1)
h3=ParagraphStyle("h3",fontName="DVB",fontSize=9.4,leading=13,textColor=GOLD,spaceBefore=10,spaceAfter=3,keepWithNext=1)
li=ParagraphStyle("li",parent=body,spaceAfter=3)

class Rule(Flowable):
    def __init__(s): super().__init__(); s.height=8
    def wrap(s,aw,ah): s.width=aw; return aw,8
    def draw(s):
        s.canv.setStrokeColor(RULE); s.canv.setLineWidth(0.6); s.canv.line(0,5,s.width,5)

def inline(t):
    t=t.replace("&","&amp;").replace("<","&lt;").replace(">","&gt;")
    t=re.sub(r"\*\*(.+?)\*\*",r"<b>\1</b>",t)
    t=re.sub(r"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?!\w)",r"<i>\1</i>",t)
    t=re.sub(r"`(.+?)`",r'<font name="DVM" size="8.6">\1</font>',t)
    return t

story=[]; i=3; bullets=[]
def flush():
    global bullets
    if bullets:
        story.append(ListFlowable([ListItem(Paragraph(inline(b),li),leftIndent=13,value="•") for b in bullets],
            bulletType="bullet",start="•",bulletFontName="DVB",bulletFontSize=7,bulletColor=BUL,leftIndent=13,bulletOffsetY=-1))
        story.append(Spacer(1,2)); bullets=[]
para=[]
def flushp():
    global para
    if para: story.append(Paragraph(inline(" ".join(para)),body)); story.append(Spacer(1,6)); para=[]
cur=None
while i<len(lines):
    l=lines[i]
    if l.startswith("## "):
        flushp(); flush(); story.append(Paragraph(inline(l[3:]),h2)); _r=Rule(); _r.keepWithNext=1; story.append(_r)
    elif l.startswith("### "):
        flushp(); flush(); story.append(Paragraph(inline(l[4:]).upper(),h3))
    elif l.startswith("- "):
        flushp(); bullets.append(l[2:].strip())
    elif l.startswith("  ") and bullets and l.strip():
        bullets[-1]+=" "+l.strip()
    elif not l.strip():
        flushp(); flush()
    else:
        flush(); para.append(l.strip())
    i+=1
flushp(); flush()

def first(c,doc):
    c.saveState()
    c.setFillColor(INK); c.rect(0,H-HEADER,W,HEADER,stroke=0,fill=1)
    c.setFillColor(YEL); c.rect(0,H-HEADER-4,W,4,stroke=0,fill=1)
    c.setFillColor(HexColor("#9A9AA0")); c.setFont("DV",8)
    c.drawString(57,H-43,"GRAVITON.TOOLS  ·  RELEASE NOTES")
    c.setFont("DVB",30); c.setFillColor(HexColor("#FFFFFF")); c.drawString(57,H-87,app+" ")
    c.setFillColor(YEL); c.drawString(57+pdfmetrics.stringWidth(app+" ","DVB",30),H-87,ver)
    c.setFillColor(HexColor("#C8C8CC")); c.setFont("DV",9.4); c.drawString(57,H-115,meta)
    foot(c); c.restoreState()
def later(c,doc):
    c.saveState(); c.setFillColor(YEL); c.rect(0,H-5,W,5,stroke=0,fill=1); foot(c); c.restoreState()
def foot(c):
    c.setFont("DV",7); c.setFillColor(GREY)
    c.drawString(57,38,f"{app} {footer_label} · Release notes")
    c.drawRightString(W-RM,38,str(c.getPageNumber()))

doc=BaseDocTemplate(out,pagesize=letter,title=f"{title} Release Notes",author="Graviton.tools")
f1=Frame(LM,60,W-LM-RM,H-HEADER-60-26,id="f1",leftPadding=0,rightPadding=0)
f2=Frame(LM,60,W-LM-RM,H-60-54,id="f2",leftPadding=0,rightPadding=0)
doc.addPageTemplates([PageTemplate(id="first",frames=[f1],onPage=first,autoNextPageTemplate="later"),
                      PageTemplate(id="later",frames=[f2],onPage=later)])
def _hdr(f): return isinstance(f,Rule) or (isinstance(f,Paragraph) and f.style.name in ("h2","h3"))
_final=[]; _i=0
while _i<len(story):
    if _hdr(story[_i]):
        _g=[]
        while _i<len(story) and (_hdr(story[_i]) or isinstance(story[_i],Spacer)): _g.append(story[_i]); _i+=1
        if _i<len(story): _g.append(story[_i]); _i+=1
        _final.append(KeepTogether(_g))
    else: _final.append(story[_i]); _i+=1
doc.build(_final)
