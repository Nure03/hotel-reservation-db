"""Builds docs/erd.dot and renders docs/erd.png and docs/erd.svg (crow's foot notation).
Run from the repository root: python3 tools/make-erd.py (needs Graphviz)."""
import subprocess, html

tables = {
 "hotel": [("hotel_id","integer","PK"),("name","varchar(100)","UQ"),("city","varchar(60)",""),("address","varchar(200)",""),("star_rating","smallint","CK 1-5"),("phone","varchar(20)",""),("email","varchar(120)","UQ")],
 "room_type": [("room_type_id","smallint","PK"),("code","varchar(5)","UQ"),("name","varchar(50)","UQ"),("max_occupancy","smallint","CK 1-8"),("bed_setup","varchar(50)","")],
 "room": [("room_id","integer","PK"),("hotel_id","integer","FK"),("room_type_id","smallint","FK"),("room_number","varchar(6)","UQ*"),("floor","smallint","CK"),("status","varchar(12)","CK")],
 "room_rate": [("rate_id","integer","PK"),("hotel_id","integer","FK"),("room_type_id","smallint","FK"),("valid_during","daterange","EX"),("nightly_rate","numeric(8,2)","CK > 0")],
 "guest": [("guest_id","integer","PK"),("first_name","varchar(50)",""),("last_name","varchar(50)",""),("email","varchar(120)","UQ ci"),("phone","varchar(20)","null"),("nationality","char(2)","CK"),("created_at","timestamptz","")],
 "staff": [("staff_id","integer","PK"),("hotel_id","integer","FK"),("manager_id","integer","FK null"),("first_name","varchar(50)",""),("last_name","varchar(50)",""),("role","varchar(20)","CK"),("email","varchar(120)","UQ"),("hired_on","date","")],
 "reservation": [("reservation_id","integer","PK"),("guest_id","integer","FK"),("hotel_id","integer","FK"),("booked_by_staff","integer","FK null"),("channel","varchar(8)","CK"),("status","varchar(11)","CK"),("adults","smallint","CK"),("children","smallint","CK"),("booked_at","timestamptz",""),("special_requests","varchar(500)","null")],
 "reservation_room": [("reservation_id","integer","PK FK"),("room_id","integer","PK FK"),("hotel_id","integer","FK x2"),("stay","daterange","EX CK"),("room_total","numeric(10,2)","CK"),("released_at","timestamptz","null")],
 "service": [("service_id","smallint","PK"),("name","varchar(60)","UQ"),("category","varchar(15)","CK"),("unit_price","numeric(8,2)","CK"),("is_active","boolean","")],
 "service_charge": [("charge_id","integer","PK"),("reservation_id","integer","FK"),("service_id","smallint","FK"),("quantity","smallint","CK 1-50"),("unit_price","numeric(8,2)","CK"),("charged_at","timestamptz","")],
 "payment": [("payment_id","integer","PK"),("reservation_id","integer","FK"),("kind","varchar(7)","CK"),("method","varchar(13)","CK"),("amount","numeric(10,2)","CK sign"),("paid_at","timestamptz","")],
 "review": [("reservation_id","integer","PK FK"),("rating","smallint","CK 1-5"),("comment","varchar(2000)","null"),("created_at","timestamptz","")],
 "reservation_status_log": [("log_id","bigint","PK"),("reservation_id","integer","FK"),("old_status","varchar(11)","null"),("new_status","varchar(11)",""),("changed_at","timestamptz",""),("changed_by","text","")],
}
HEAD = "#2F2F2F"; ACC = "#F2C200"; LINE = "#2F2F2F"; GREY = "#6B6B6B"

def label(name, cols):
    head_bg = ACC if name == "reservation_room" else HEAD
    head_fg = "#1A1A1A" if name == "reservation_room" else "white"
    rows = [f'<TR><TD COLSPAN="3" BGCOLOR="{head_bg}" ALIGN="LEFT"><FONT COLOR="{head_fg}" POINT-SIZE="13"><B> {name} </B></FONT></TD></TR>']
    for c, t, k in cols:
        cname = f"<B>{html.escape(c)}</B>" if "PK" in k else html.escape(c)
        rows.append(f'<TR><TD ALIGN="LEFT">{cname}</TD><TD ALIGN="LEFT"><FONT COLOR="{GREY}">{html.escape(t)}</FONT></TD>'
                    f'<TD ALIGN="LEFT" PORT="{c}"><FONT COLOR="{GREY}" POINT-SIZE="9">{(html.escape(k) if k else " ") + ("&#160;&#160;&#160;&#160;" if name == "staff" and c in ("staff_id", "manager_id") else "")}</FONT></TD></TR>')
    return '<<TABLE BORDER="1" CELLBORDER="0" CELLSPACING="0" CELLPADDING="3" COLOR="#2F2F2F">' + "".join(rows) + "</TABLE>>"

# (parent, child, parent_end, child_end, label)
ONE = "teetee"; ZERO_ONE = "teeodot"; MANY0 = "crowodot"; MANY1 = "crowtee"
rels = [
 ("hotel","room",ONE,MANY1,""), ("room_type","room",ONE,MANY0,""),
 ("hotel","room_rate",ONE,MANY0,""), ("room_type","room_rate",ONE,MANY0,""),
 ("hotel","staff",ONE,MANY1,"employs"),
 ("guest","reservation",ONE,MANY0,"makes"), ("hotel","reservation",ONE,MANY0,""),
 ("staff","reservation",ZERO_ONE,MANY0,"takes"),
 ("reservation","reservation_room",ONE,MANY1,"holds"), ("room","reservation_room",ONE,MANY0,"assigned"),
 ("reservation","service_charge",ONE,MANY0,""), ("service","service_charge",ONE,MANY0,""),
 ("reservation","payment",ONE,MANY0,""), ("reservation","review",ONE,ZERO_ONE,""),
 ("reservation","reservation_status_log",ONE,MANY1,"audited by"),
]
pos = {  # column, row on a grid; y grows downward here
 "room_type": (0, 0), "room_rate": (1, 0),
 "room": (0, 1), "hotel": (1, 1), "staff": (2, 1),
 "reservation_room": (0, 2), "reservation": (1, 2), "review": (2, 2), "service": (3, 2),
 "guest": (0, 3), "payment": (1, 3), "reservation_status_log": (2, 3), "service_charge": (3, 3),
}
COLW, ROWS = 3.55, {0: 0.0, 1: 2.55, 2: 5.6, 3: 9.0}
out = ['digraph erd {', 'graph [splines=line, pad=0.25, fontname="Liberation Sans", bgcolor="white", outputorder=edgesfirst];',
       'node [shape=plaintext, fontname="Liberation Sans", fontsize=11, pin=true];',
       f'edge [color="{LINE}", penwidth=1.3, dir=both, arrowsize=1.0];']
for n, cols in tables.items():
    c, r = pos[n]
    out.append(f'{n} [label={label(n, cols)}, pos="{c*COLW:.2f},{-ROWS[r]:.2f}!"];')
for p, c, pe, ce, lab in rels:
    out.append(f'{p} -> {c} [arrowtail={pe}, arrowhead={ce}];')
# self-reference staff.manager_id -> staff.staff_id drawn as a bracket on the right
out.append('p1 [shape=point, width=0.01, style=invis, pos="8.80,-1.80!"];')
out.append('p2 [shape=point, width=0.01, style=invis, pos="8.80,-2.31!"];')
out.append('staff:staff_id:e -> p1 [dir=back, arrowtail=teeodot];')
out.append('p1 -> p2 [dir=none];')
out.append('p2 -> staff:manager_id:e [dir=forward, arrowhead=crowodot];')
legend = ('<<TABLE BORDER="1" CELLBORDER="0" CELLSPACING="0" CELLPADDING="4" COLOR="#2F2F2F">'
          f'<TR><TD ALIGN="LEFT" BGCOLOR="{HEAD}"><FONT COLOR="white"><B> Key </B></FONT></TD></TR>'
          '<TR><TD ALIGN="LEFT">PK primary key   FK foreign key   UQ unique</TD></TR>'
          '<TR><TD ALIGN="LEFT">CK check constraint   EX exclusion constraint</TD></TR>'
          '<TR><TD ALIGN="LEFT">ci case-insensitive   null optional column</TD></TR>'
          '<TR><TD ALIGN="LEFT">UQ* unique with hotel_id   FK x2 in two composite FKs</TD></TR>'
          '<TR><TD ALIGN="LEFT">Line ends: two bars = exactly one; bar and circle = zero or one;</TD></TR>'
          '<TR><TD ALIGN="LEFT">crow and bar = one or many; crow and circle = zero or many</TD></TR>'
          '<TR><TD ALIGN="LEFT">staff.manager_id refers back to staff (self-reference)</TD></TR>'
          '</TABLE>>')
out.append(f'legend [label={legend}, fontsize=10.5, pos="11.0,-0.55!"];')
out.append('}')
open("docs/erd.dot","w").write("\n".join(out))
subprocess.run(["neato","-n","-Tpng","-Gdpi=220","docs/erd.dot","-o","docs/erd.png"],check=False)
subprocess.run(["neato","-Tpng","-Gdpi=220","docs/erd.dot","-o","docs/erd.png"],check=True)
subprocess.run(["neato","-Tsvg","docs/erd.dot","-o","docs/erd.svg"],check=True)
print("ok")
