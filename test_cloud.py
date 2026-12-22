import tempfile, os
with tempfile.TemporaryDirectory() as d:
    os.environ['CLOUD_DATA']=d
    from app import app
    a,b,c=[app.test_client() for i in range(3)]
    h={'X-Cloud':'1'}
    credentials=dict(login='user1',password='long test password')
    assert a.post('/api/register',json=credentials,headers=h).status_code==200
    assert b.post('/api/register',json=credentials,headers=h).status_code==409
    assert b.post('/api/register',json=dict(credentials,login='user2'),headers=h).status_code==200
    uploaded=a.put('/files/'+'a'*32+'_test',data=b'file',headers=h)
    assert uploaded.status_code==201
    fid=a.get('/files/').json[0]['id']
    assert uploaded.json=={'id':fid,'size':4}
    with a.get('/files/'+fid) as downloaded:
        assert downloaded.data==b'file'
    assert b.get('/files/').json==[]
    assert c.get('/files/').status_code==401
    assert b.get('/files/'+fid).status_code==404
    assert b.delete('/files/'+fid,headers=h).status_code==404
    assert b.post('/share/'+fid,headers=h).status_code==404
    assert a.post('/share/'+fid).status_code==403
    url='/s/'+a.post('/share/'+fid,headers=h).json['share']
    with c.get(url) as r:
        assert r.data==b'file'
    assert a.delete('/share/'+fid,headers=h).status_code==200
    assert c.get(url).status_code==404
    assert a.post('/api/logout',headers=h).status_code==200
    assert a.get('/files/').status_code==401
    assert a.post('/api/login',json=credentials,headers=h).status_code==200
    assert a.get('/files/').json[0]['id']==fid
    print('OK')
