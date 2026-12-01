document.getElementById("app").innerHTML = "\n<h1>座位实时状态</h1><p id=\"summary\" role=\"status\">正在加载…</p>\n<p>绿色 = 空闲；红色 = 已占。每格代表一个座位，每秒刷新当前窗口。可浏览全部座位，每页最多 1,048,576 个。</p>\n<label>起始座位 <input id=\"start\" type=\"number\" value=\"1\" min=\"1\" step=\"1048576\"></label><button id=\"show\">显示窗口</button>\n<p id=\"range\"></p><div class=\"map\"><canvas id=\"map\" width=\"1024\" height=\"1024\" role=\"img\" aria-label=\"当前窗口的座位状态图，绿色空闲、红色已占。文本统计显示在图上方。\">请查看上方文本统计。</canvas></div>\n<p id=\"error\" role=\"alert\"></p><p><a href=\"/api/v1/metrics\">统计 JSON</a> · <a href=\"/api/v1/list\">完整座位列表（大规模时数据较大）</a></p>\n";

const canvas=document.getElementById('map'),ctx=canvas.getContext('2d');let skipped=false,timer;
async function refresh(){clearTimeout(timer);if(document.hidden||skipped){timer=setTimeout(refresh,1000);return}
try{const mr=await fetch('/api/v1/metrics');if(!mr.ok)throw Error('统计读取失败');const m=await mr.json();
const start=Math.max(1,Math.min(m.total,Number(document.getElementById('start').value)||1)),count=Math.min(1048576,m.total-start+1);
const r=await fetch('/api/v1/map?start='+start+'&count='+count);if(!r.ok)throw Error('状态图读取失败');const bits=new Uint8Array(await r.arrayBuffer());
const height=Math.ceil(count/1024);canvas.height=height;const image=ctx.createImageData(1024,height);let occupied=0;
for(let i=0;i<count;i++){const taken=(bits[i>>3]>>(i&7))&1;occupied+=taken;const p=i*4;image.data[p]=taken?235:42;image.data[p+1]=taken?85:190;image.data[p+2]=taken?99:130;image.data[p+3]=255}ctx.putImageData(image,0,0);
document.getElementById('summary').textContent='共 '+m.total.toLocaleString()+' 座，已占 '+m.occupied.toLocaleString()+'，空闲 '+m.free.toLocaleString()+'；'+new Date().toLocaleTimeString();
document.getElementById('range').textContent='当前 '+start+'–'+(start+count-1)+'，其中已占 '+occupied;document.getElementById('error').textContent='';
}catch(e){document.getElementById('error').textContent=String(e)}finally{timer=setTimeout(refresh,1000)}}
const container=document.querySelector('.map');container.addEventListener('contentvisibilityautostatechange',e=>{skipped=e.skipped;if(!skipped)refresh()});
if(!('contentVisibility' in document.documentElement.style)){new IntersectionObserver(entries=>{skipped=!entries[0].isIntersecting;if(!skipped)refresh()},{rootMargin:'200px'}).observe(container)}
document.getElementById('show').addEventListener('click',refresh);document.addEventListener('visibilitychange',()=>{if(!document.hidden)refresh()});refresh();
