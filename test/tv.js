// Tivi webOS giả lập
const https=require('https'),http=require('http'),fs=require('fs'),{WebSocketServer}=require('ws');
const log=(...a)=>console.log(...a);let power='Active',vol=12;const mains=new Set();
const mode=process.argv[2]||'tls',cert=process.argv[3]||'a';
const srv=mode==='tls'?https.createServer({key:fs.readFileSync(cert+'.key'),cert:fs.readFileSync(cert+'.crt')}):http.createServer();
const w=new WebSocketServer({server:srv});
w.on('connection',(s,r)=>{
 if(r.url.startsWith('/ptr')){log('PTR open');s.on('message',m=>log('BTN',JSON.stringify(m.toString())));return}
 mains.add(s);s.on('close',()=>mains.delete(s));
 s.on('message',m=>{const o=JSON.parse(m),R=(p,t='response')=>s.send(JSON.stringify({type:t,id:o.id,payload:p}));
  if(o.type==='register'){const sg=!!o.payload.manifest.signatures;log('REG signed='+sg,'perms='+o.payload.manifest.permissions.length);s.sg=sg;
   if(process.argv[4]==='new'&&sg)return s.send(JSON.stringify({type:'error',id:o.id,error:'403 Pairing rejected: blacklisted certificate detected',payload:{}}));
   if(process.argv[4]==='deny'){R({pairingType:'PROMPT',returnValue:true});return setTimeout(()=>s.send(JSON.stringify({type:'error',id:o.id,error:'403 User denied access',payload:{}})),200)}
 if(o.payload['client-key']==='K1')return R({'client-key':'K1'},'registered');
   log('PAIR prompt');R({pairingType:'PROMPT',returnValue:true});setTimeout(()=>R({'client-key':'K1'},'registered'),500);return}
  log('REQ',o.id,o.uri,JSON.stringify(o.payload));
  if(o.uri.endsWith('getPointerInputSocket')&&process.argv[4]==='p401'&&s.sg)s.send(JSON.stringify({type:'error',id:o.id,error:'401 insufficient permissions',payload:{}}));
  else if(o.uri.endsWith('getPointerInputSocket'))R({returnValue:true,socketPath:(mode==='tls'?'wss':'ws')+'://10.9.9.9:'+srv.address().port+'/ptr?x=1'});
  else if(o.uri.endsWith('getVolume'))R({returnValue:true,volumeStatus:{volume:vol,muteStatus:false}});
  else if(o.uri.endsWith('getPowerState'))R({returnValue:true,state:power});
  else if(o.uri.endsWith('getinfo'))R({returnValue:true,wiredInfo:{macAddress:'00:00:00:00:00:00'},wifiInfo:{macAddress:'A8:23:FE:01:02:03'}});
  else if(o.uri.endsWith('listLaunchPoints'))R({returnValue:true,launchPoints:[{id:'netflix',title:'Netflix'},{id:'x',title:'Đ'.repeat(70000)}]});
  else if(o.uri.endsWith('registerRemoteKeyboard'))R({returnValue:true,subscribed:true,currentWidget:{focus:true}});
  else if(o.uri.endsWith('getForegroundAppInfo'))R({returnValue:true,appId:'youtube.leanback.v4'});
  else if(o.uri.endsWith('insertText'))R({returnValue:false},'error');
  else R({returnValue:true});
  if(o.uri.endsWith('turnOff')){log('TV OFF');setTimeout(()=>process.exit(0),100)}
 })});
srv.listen(mode==='tls'?3001:3000,'127.0.0.1',()=>log('LISTEN'));
