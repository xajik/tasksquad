const sharp=require('sharp'),fs=require('fs')
process.chdir(__dirname)
const dir='../../assets/screenshots/en-US/iphone-18-pro-max/'
const src=fs.readdirSync(dir).filter(x=>x.endsWith('.jpg')).sort().map(x=>dir+x)
const svg=(w,h,s)=>Buffer.from(`<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}">${s}</svg>`)
const text=(x,y,t,size,color='#fff',weight=700)=>`<text x="${x}" y="${y}" fill="${color}" font-family="Arial" font-size="${size}" font-weight="${weight}" letter-spacing="-${size*.035}">${t}</text>`
const rounded=async(file,w,h,r)=>sharp(file).resize(w,h,{position:'north'}).composite([{input:svg(w,h,`<rect width="100%" height="100%" rx="${r}" fill="white"/>`),blend:'dest-in'}]).png().toBuffer()
const mint='#86f5cb',blue='#a0c4ff'
async function frame(name,i,a,b,sub,store=false){
const w=store?1320:1080,h=store?2868:1920,x=store?94:80,top=store?620:537,sw=w-2*x,sh=h-top+120
const accent=i%2?blue:mint
const bg=svg(w,h,`<defs><linearGradient id="g" x2=".65" y2="1"><stop stop-color="#101632"/><stop offset=".58" stop-color="#243d98"/><stop offset="1" stop-color="#648cff"/></linearGradient></defs><rect width="100%" height="100%" fill="url(#g)"/>`+
Array.from({length:15},(_,j)=>`<circle cx="${w*.97}" cy="${h*.67}" r="${w*.6+j*45}" stroke="${accent}" stroke-opacity=".22" stroke-width="2" fill="none"/>`).join('')+
text(x+84,125,'TaskSquad',44)+text(x,store?308:266,a,store?116:89)+text(x,store?433:365,b,store?116:89,accent)+text(x,store?535:456,sub,store?48:39,'#fff',400)+
`<rect x="${x-9}" y="${top-9}" width="${sw+18}" height="${sh+18}" rx="70" fill="#101633"/>`)
await sharp(bg).composite([{input:await rounded('../../assets/branding/TaskSquad-1024.png',64,64,15),left:x,top:77},{input:await rounded(src[i],sw,sh,61),left:x,top}]).removeAlpha().png().toFile(name+'.png')
}
;(async()=>{
const slides=[
[0,'Humans and agents','work together.','One inbox for your whole team.'],
[1,'Pick up where','your agent paused.','Read the draft and answer in the same thread.'],
[2,'Review the plan','with your team.','Keep open questions beside the project notes.'],
[3,'Who’s online?','Check your agents.','See who’s available before you assign work.']]
for(let [i,...lines] of slides)await frame('store/0'+(i+1),i,...lines,true)
const cuts=[
[slides[0],[1,'Your agent asks','about a screenshot.','A teammate can answer in the thread.'],[2,'Keep the next','decision in reach.','Share the plan in TaskSquad.    tasksquad.ai']],
[[0,'Which task','needs you?','Look for the draft waiting for input.'],[1,'Read the draft.','Check the question.','Should the release include a screenshot?'],[1,'Reply from','your phone.','Keep the team in the loop.    tasksquad.ai']],
[[2,'Whose hours','should we show?','A planning question for the whole team.'],[3,'Check who’s','available.','Find the right agent for the next task.'],[0,'Follow the work','in one inbox.','Humans and agents together.    tasksquad.ai']]]
for(let [j,cut] of cuts.entries())for(let [k,f] of cut.entries())await frame('frames/'+j+k,...f)
})()
