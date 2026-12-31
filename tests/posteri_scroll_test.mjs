// Popis postera u okomitom i vodoravnom prozoru: bez beskonacnog slaganja, scroll do kraja i natrag.
// node posteri_scroll_test.mjs <index.html>   (treba Chrome; podaci su izmisljeni, posluzitelj se ne dira)
import http from 'node:http'; import fs from 'node:fs'; import os from 'node:os'; import path from 'node:path'; import {spawn} from 'node:child_process';
const html=fs.readFileSync(process.argv[2]), wait=ms=>new Promise(r=>setTimeout(r,ms));
const srv=http.createServer((q,r)=>{ if(q.url.split('?')[0]==='/'){ r.setHeader('content-type','text/html; charset=utf-8'); r.end(html);} else { r.statusCode=q.url.startsWith('/api')?500:404; r.end('{"error":"proba"}'); } }).listen(0,'127.0.0.1');
await new Promise(r=>srv.on('listening',r));
const dir=fs.mkdtempSync(path.join(os.tmpdir(),'jcscroll-'));
const ch=spawn(process.env.CHROME||'C:/Program Files/Google/Chrome/Application/chrome.exe',['--headless=new','--remote-debugging-port=0','--user-data-dir='+dir,'--no-first-run','about:blank'],{stdio:'ignore'});
let port; for(let i=0;i<100&&!port;i++){ await wait(100); try{ port=fs.readFileSync(path.join(dir,'DevToolsActivePort'),'utf8').split('\n')[0]; }catch{} }
const tab=(await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find(t=>t.type==='page');
const ws=new WebSocket(tab.webSocketDebuggerUrl); await new Promise(r=>ws.onopen=r);
let id=0; const wt={}; ws.onmessage=m=>{ const d=JSON.parse(m.data); if(d.id) wt[d.id](d); };
const cmd=(method,params={})=>new Promise(r=>{ wt[++id]=r; ws.send(JSON.stringify({id,method,params})); });
const ev=async e=>{ const d=await cmd('Runtime.evaluate',{expression:`(async()=>{${e}})()`,awaitPromise:true,returnByValue:true}); if(d.result?.exceptionDetails) throw Error(JSON.stringify(d.result.exceptionDetails).slice(0,600)); return d.result.result.value; };
let bad=0; const ROWS=Number(process.env.ROWS||2754);
const SIZES=(process.env.SIZES||'1080x1920,1440x2560,1152x2048,1157x2048,1160x2048,864x1536,720x1280,1536x864,1920x1080,2560x1317,1152x700').split(',').map(s=>s.split('x').map(Number));
const NAZIVI=['Kratko','Film s vrlo dugim nazivom koji se lomi u dva reda na uskoj kartici postera'];
for(const [w,h] of SIZES){
  await cmd('Emulation.setDeviceMetricsOverride',{width:w,height:h,deviceScaleFactor:1,mobile:false});
  await cmd('Page.navigate',{url:`http://127.0.0.1:${srv.address().port}/?${w}x${h}`}); await wait(900);
  const r=await ev(`
    const W=ms=>new Promise(r=>setTimeout(r,ms)), D=document.documentElement;
    document.querySelectorAll('section.tab').forEach(x=>x.classList.toggle('active',x.id==='tab-jellyfin'));
    window.__n=0; const g=document.querySelector('#jf-grid'); g.hidden=false; document.querySelector('#jf-table').parentNode.hidden=true;
    new MutationObserver(m=>m.forEach(x=>x.addedNodes.forEach(y=>{ if(y.dataset&&y.dataset.i==='0') __n++; }))).observe(g,{childList:true,subtree:true});
    const NZ=${JSON.stringify(NAZIVI)}, rows=Array.from({length:${ROWS}},(_,i)=>({id:'x'+i,name:i+' '+NZ[i%7===0?1:0],year:2000,on_disk:true,size:1,place:'nas'}));
    jfGrid(rows,'jf-movies',r=>jfCard(r,'jf-movies',[['Lokacija','<span class="pill nas">NAS</span>'],['Dodano','31. 12. 2026.']]),'prazno');
    await W(600); const mir=__n;
    // korak po korak: polozaj se izmedu koraka ne smije sam mijenjati
    let skok=0; for(let i=0;i<25;i++){ scrollBy(0,700); await W(60); const y=scrollY; await W(60); if(Math.abs(scrollY-y)>2) skok++; }
    const poslije=__n;
    // do dna: visine se popune kad se blokovi iscrtaju, zato se ceka da se polozaj smiri (najvise 5 s)
    const zad=()=>{ const z=[...g.querySelectorAll('.pc')].at(-1), r=z&&z.getBoundingClientRect(); return !!r&&z.textContent.includes('${ROWS-1} ')&&r.bottom>0&&r.bottom<=innerHeight; };
    let kraj=-1, mirno=0, kor=0; for(;kor<40&&mirno<4;kor++){ scrollTo(0,D.scrollHeight); await W(120); mirno=scrollY===kraj&&zad()?mirno+1:0; kraj=scrollY; }
    await W(500);
    const o={build:mir,poslije,ukupno:__n,skok,stoji:scrollY===kraj,dno:Math.abs(scrollY+innerHeight-D.scrollHeight)<2,zadnji:zad(),kor,cols:JFG.cols,pravi:jfgCols(),sb:innerWidth-D.clientWidth};
    scrollTo(0,0); const vrh=()=>scrollY===0&&!!g.querySelector('.pg').firstChild; for(let i=0;i<30&&!vrh();i++) await W(100); await W(300); o.vrh=vrh();
    return o;`);
  const ok=r.ukupno<=2&&!r.skok&&r.stoji&&r.dno&&r.zadnji&&r.vrh&&r.cols===r.pravi; if(!ok) bad++;
  console.log(ok?'OK  ':'LOSE',`${w}x${h}`,JSON.stringify(r));
}
ws.close(); ch.kill(); srv.close(); await wait(500); try{ fs.rmSync(dir,{recursive:true,force:true}); }catch{}
console.log(bad?`PALO ${bad}`:'SVE PROSLO'); process.exit(bad?1:0);
