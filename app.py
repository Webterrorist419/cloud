import hashlib
import os
import re
import secrets
import shutil
import sqlite3
import time
from pathlib import Path
from flask import Flask, request, g, jsonify, send_file, abort
from werkzeug.security import generate_password_hash, check_password_hash

app = Flask(__name__, static_folder=None)
LIMIT = 5 * 1024**3
app.config['MAX_CONTENT_LENGTH'] = LIMIT
ROOT = Path(os.environ.get('CLOUD_DATA', '/var/lib/kelvorian-cloud'))
ROOT.mkdir(exist_ok=True, parents=True)
COOKIE = '__Host-kcloud'
TTL = 7 * 86400
METHOD = 'scrypt:32768:8:3'

def connect():
    db = sqlite3.connect(ROOT / 'cloud.sqlite', timeout=15)
    db.row_factory = sqlite3.Row
    return db

with connect() as db:
    db.executescript("""
    CREATE TABLE IF NOT EXISTS users(login TEXT PRIMARY KEY, password TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS sessions(token TEXT PRIMARY KEY, owner TEXT, expires INTEGER);
    CREATE TABLE IF NOT EXISTS files(id TEXT PRIMARY KEY, owner TEXT, name TEXT,
        size INTEGER, time INTEGER, share TEXT UNIQUE);
    CREATE INDEX IF NOT EXISTS by_owner ON files(owner);
    """)
db.close()

@app.after_request
def headers(response):
    response.headers['Cache-Control'] = 'private, no-store'
    response.headers['X-Content-Type-Options'] = 'nosniff'
    response.headers['Referrer-Policy'] = 'no-referrer'
    response.headers['X-Frame-Options'] = 'DENY'
    if request.path.startswith(('/files/', '/s/')) and request.path != '/files/':
        response.headers['Content-Security-Policy'] = "sandbox; default-src 'none'"
    return response

@app.before_request
def setup():
    if request.method not in ('GET','HEAD','OPTIONS'):
        if request.headers.get('X-Cloud') != '1':
            abort(403)
    g.db = connect()
    g.token = hashlib.sha256(request.cookies.get(COOKIE,'').encode()).hexdigest()
    session = g.db.execute('SELECT owner FROM sessions WHERE token=? AND expires>?',
                           (g.token,time.time())).fetchone()
    g.user = session[0] if session else None
    if request.endpoint in ('files','file','share') and not g.user:
        abort(401)

@app.teardown_request
def close(error):
    if 'db' in g:
        g.db.close()

@app.get('/')
def home():
    return send_file('index.html')

@app.get('/favicon.svg')
def icon():
    return send_file('favicon.svg')

@app.get('/api/me')
def me():
    return jsonify(user=g.user)

@app.post('/api/<action>')
def auth(action):
    if action == 'logout':
        with g.db:
            g.db.execute('DELETE FROM sessions WHERE token=?',(g.token,))
        response = jsonify(user=None)
        response.delete_cookie(COOKIE, secure=True, httponly=True, samesite='Lax')
        return response
    if action not in ('register','login'):
        abort(404)
    request.max_content_length = 4096
    data = request.get_json()
    if not isinstance(data,dict):
        abort(400)
    login, password = data.get('login'),data.get('password')
    if not isinstance(login,str) or not re.fullmatch('[a-zA-Z0-9_-]{3,32}',login):
        abort(400)
    if not isinstance(password,str) or not 15 <= len(password) <= 128:
        abort(400)
    login = login.lower()
    token = secrets.token_urlsafe(32)
    with g.db:
        if action == 'register':
            hashed = generate_password_hash(password,method=METHOD)
            try:
                g.db.execute('INSERT INTO users VALUES (?,?)',(login,hashed))
            except sqlite3.IntegrityError:
                abort(409)
        else:
            row = g.db.execute('SELECT password FROM users WHERE login=?',(login,)).fetchone()
            if not row:
                generate_password_hash(password,method=METHOD)
                abort(401)
            if not check_password_hash(row[0],password):
                abort(401)
        g.db.execute('DELETE FROM sessions WHERE expires<=? OR token=?',(time.time(),g.token))
        g.db.execute('INSERT INTO sessions VALUES (?,?,?)',
                     (hashlib.sha256(token.encode()).hexdigest(),login,time.time()+TTL))
    response = jsonify(user=login)
    response.set_cookie(COOKIE,token,max_age=TTL,secure=True,httponly=True,samesite='Lax')
    return response

@app.get('/files/')
def files():
    return jsonify([dict(row) for row in g.db.execute(
        'SELECT id,name,size,time,share FROM files WHERE owner=?',(g.user,))])

def download(row):
    if not row or not (ROOT / row['id']).is_file():
        abort(404)
    return send_file(ROOT / row['id'],as_attachment=True,download_name=row['name'],
                     mimetype='application/octet-stream')

@app.route('/files/<key>',methods=['PUT','GET','DELETE'])
def file(key):
    if request.method == 'PUT':
        name = key[33:]
        if not re.fullmatch('[0-9a-f]{32}_.+',key) or len(name.encode())>222 or re.search(r'[\x00-\x1f\x7f\\]',name):
            abort(400)
        size = request.content_length
        if size is None:
            abort(411)
        def check():
            used,count = g.db.execute('SELECT coalesce(sum(size),0),count(*) FROM files WHERE owner=?',(g.user,)).fetchone()
            if used+size>LIMIT or count>=2000:
                abort(413)
        check()
        if shutil.disk_usage(ROOT).free < size+1024**3:
            abort(507)
        fid = secrets.token_hex(16)
        path = ROOT / fid
        with path.open('xb') as out:
            try:
                shutil.copyfileobj(request.stream,out,1024*1024)
                if out.tell()!=size:
                    abort(400)
                out.close()
                with g.db:
                    g.db.execute('BEGIN IMMEDIATE')
                    check()
                    g.db.execute('INSERT INTO files VALUES (?,?,?,?,?,NULL)',
                                 (fid,g.user,name,size,int(time.time()*1000)))
            except BaseException:
                out.close()
                path.unlink(missing_ok=True)
                raise
        return jsonify(id=fid, size=size),201
    row = g.db.execute('SELECT * FROM files WHERE id=? AND owner=?',(key,g.user)).fetchone()
    if not row:
        abort(404)
    if request.method=='DELETE':
        with g.db:
            g.db.execute('DELETE FROM files WHERE id=? AND owner=?',(key,g.user))
            (ROOT / row['id']).unlink(missing_ok=True)
        return '',204
    return download(row)

@app.route('/share/<fid>',methods=['POST','DELETE'])
def share(fid):
    token = secrets.token_urlsafe(32) if request.method=='POST' else None
    with g.db:
        if not g.db.execute('UPDATE files SET share=? WHERE id=? AND owner=?',
                            (token,fid,g.user)).rowcount:
            abort(404)
    return jsonify(share=token)

@app.get('/s/<token>')
def public(token):
    return download(g.db.execute('SELECT * FROM files WHERE share=?',(token,)).fetchone())
