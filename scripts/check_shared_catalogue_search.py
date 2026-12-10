import pathlib,re,sqlite3,itertools
s=pathlib.Path('Stocked/GrowthDatabase.swift').read_text()
pattern=r'CREATE INDEX IF NOT EXISTS (public_recipe_search_cover_v1)\s+ON public_recipe_catalogue\(id DESC, search\)'
m=re.search(pattern,s)
assert m and 'INDEXED BY public_recipe_search_cover_v1' in s,'The shared-catalogue search does not use a narrow search index'
sql=re.search(r'"(SELECT payload FROM public_recipe_catalogue INDEXED BY public_recipe_search_cover_v1 WHERE .*? LIMIT \?)"',s).group(1)
d=sqlite3.connect(':memory:')
d.execute('CREATE TABLE public_recipe_catalogue(id INTEGER PRIMARY KEY,source TEXT UNIQUE NOT NULL, payload BLOB NOT NULL, search TEXT NOT NULL)')
terms=['ickp','ive oil','chicken','crème','100%','a_b','"quote"','oi','tex-mex','birthday cake','pepper 100%','chickpea pepper','zero','brûlée','CHICKEN']
d.executemany('INSERT INTO public_recipe_catalogue VALUES(?,?,?,?)',((i,str(i),str(i).encode()+b':'+bytes(4000),('chicken pepper' if i%13 else 'beef')+(' chickpea' if i%53==0 else '')+(' olive oil' if i%79==0 else '')+(' crème tex-mex 100% a_b "quote" birthday cake' if i%97==0 else '')) for i in range(1,12004)))
d.execute(m.group(0))
def check(term,limit):
 words=term.split(); conditions=' AND '.join('instr(search, ?) > 0' for _ in words)
 old='SELECT payload FROM public_recipe_catalogue WHERE '+conditions+' ORDER BY id DESC LIMIT ?'
 new=sql.replace(r'\(conditions)',conditions)
 a=d.execute(old,[*words,limit]).fetchall()
 b=d.execute(new,[*words,limit]).fetchall()
 assert a==b,(term,limit)
 return a
for term,limit in itertools.product(terms,[1,8,120]):check(term,limit)
d.execute("UPDATE public_recipe_catalogue SET search='legacy newmarker' WHERE id=1")
assert len(check('newmarker',8))==1
d.execute("DELETE FROM public_recipe_catalogue WHERE id=1")
assert not check('newmarker',8)
d.execute("INSERT INTO public_recipe_catalogue VALUES(13000,'new',x'39','another newmarker')")
assert check('newmarker',8)==[(b'9',)]
print('48 SQL parity and write-consistency checks passed')
