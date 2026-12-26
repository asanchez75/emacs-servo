// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later
// Throwaway Chrome with the unmodified browser-gt, for local pages only.
import {spawn} from 'node:child_process'; import {rmSync} from 'node:fs';
const [,, prof, secs, extension] = process.argv; rmSync(prof, {recursive: true, force: true});
const p=spawn('google-chrome',['--headless=new','--remote-debugging-pipe','--enable-unsafe-extension-debugging','--no-first-run','--window-size=1000,1000','--user-data-dir='+prof,'about:blank'],{stdio:['ignore','ignore','ignore','pipe','pipe']});
let n=0,buf='';const w=new Map();
p.stdio[4].on('data',d=>{buf+=d;let i;while((i=buf.indexOf('\0'))>=0){const m=JSON.parse(buf.slice(0,i));buf=buf.slice(i+1);if(m.id){w.get(m.id)?.(m);w.delete(m.id)}}});
const c=(method,params={},sessionId)=>new Promise(r=>{w.set(++n,r);p.stdio[3].write(JSON.stringify({id:n,method,params,sessionId})+'\0')});
const ev=async(t,x)=>{const s=(await c('Target.attachToTarget',{targetId:t,flatten:true})).result?.sessionId;if(!s)return;const r=await c('Runtime.evaluate',{expression:x,awaitPromise:true,returnByValue:true},s);await c('Target.detachFromTarget',{sessionId:s});return r.result?.result?.value??JSON.stringify(r.result?.exceptionDetails?.exception?.description)};
const l=await c('Extensions.loadUnpacked',{path:extension});console.log('ext',JSON.stringify(l.result||l.error));
const t=(await c('Target.createTarget',{url:'chrome://extensions'})).result.targetId;await new Promise(r=>setTimeout(r,700));
console.log('toggle',await ev(t,`(async()=>{await chrome.developerPrivate.updateProfileConfiguration({inDeveloperMode:true});await chrome.developerPrivate.updateExtensionConfiguration({extensionId:'${l.result?.id}',userScriptsAccess:true});return 'ok'})()`));
const end=Date.now()+secs*1000;
// Stand in for the user: press "Allow this tab" when asked.
while(Date.now()<end){const ts=(await c('Target.getTargets')).result.targetInfos.filter(x=>x.type==='page'&&x.url.startsWith('http'));
 for(const x of ts)await ev(x.targetId,`[...document.querySelectorAll("#__browser-gt-consent button")].find(b=>b.textContent==="Allow this tab")?.click()`);
 await new Promise(r=>setTimeout(r,300))}
p.kill();process.exit(0);
