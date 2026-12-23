// Creates the public edition's compass kite from native vector paths.
// Pre-rendered resources are committed. Xcode builds need no Node dependency.
// Optional regeneration: npm install --no-save --ignore-scripts @resvg/resvg-js@2.6.2
// Then run node Scripts/render-public-art.cjs from the repository root.
const {Resvg} = require('@resvg/resvg-js');
const fs = require('node:fs');
const path = require('node:path');
const root = path.resolve(__dirname, '..');
function write(file, content) {
  const to = path.resolve(root, file);
  fs.mkdirSync(path.dirname(to), {recursive:true});
  fs.writeFileSync(to, content);
}
const outer = 'M424 132 C475 87 549 87 600 132 L892 424 C937 475 937 549 892 600 L600 892 C549 937 475 937 424 892 L132 600 C87 549 87 475 132 424 Z';
const kite = 'M709 311 C703 305 692 305 678 311 L320 465 C295 476 295 499 323 509 L454 556 L505 693 C515 720 538 720 549 695 L710 342 C716 328 716 318 709 311 Z';
const grad = '<defs>' +
  '<linearGradient id="sky" x1="0" y1="0" x2=".4" y2="1"><stop stop-color="#b7e9ff"/><stop offset=".58" stop-color="#e1edff"/><stop offset="1" stop-color="#f8faff"/></linearGradient>'+
  '<linearGradient id="base" x1=".1" y1=".12" x2=".81" y2=".88"><stop stop-color="#132b67"/><stop offset=".46" stop-color="#081b48"/><stop offset="1" stop-color="#071134"/></linearGradient>'+
  '<linearGradient id="shape" x1=".2" y1=".05" x2=".67" y2="1"><stop stop-color="#bbfff3"/><stop offset=".27" stop-color="#34e6dc"/><stop offset=".6" stop-color="#21b0ff"/><stop offset="1" stop-color="#4855ee"/></linearGradient>'+
  '<linearGradient id="edge" x1="0" y1="0" x2=".65" y2="1"><stop stop-color="#ffffff"/><stop offset=".5" stop-color="#91efff"/><stop offset="1" stop-color="#6d84ff"/></linearGradient>'+
  '<linearGradient id="glider" x1=".4" y1=".1" x2=".5" y2="1"><stop stop-color="#124992"/><stop offset=".6" stop-color="#071d5a"/><stop offset="1" stop-color="#181452"/></linearGradient>'+
  '<clipPath id="gem"><path d="'+outer+'"/></clipPath><clipPath id="flight"><path d="'+kite+'"/></clipPath></defs>';
const gem = '<path d="'+outer+'" fill="url(#shape)"/>'+
  '<g clip-path="url(#gem)"><path d="M85 637 Q482 810 943 394 L959 951 H71 Z" fill="#172ac6" opacity=".15"/>'+
  '<path d="M76 546 Q607 408 650 105 L43 90 Z" opacity=".28" fill="#e1ffff"/>'+
  '<path d="M86 506 Q435 282 948 572 Q626 222 86 506" fill="#fff" opacity=".17"/>'+
  '<path d="M142 668 Q453 900 906 571" fill="none" stroke="#79eaff" stroke-width="5" opacity=".56"/></g>'+
  '<path d="'+outer+'" stroke="url(#edge)" stroke-width="13" fill="none"/>'+
  '<path d="'+kite+'" fill="url(#glider)" stroke="#aeffff" stroke-width="8" stroke-opacity=".64"/>'+
  '<path d="M454 556 L721 298 L267 465 L282 544 Z" fill="#305e9e" opacity=".6" clip-path="url(#flight)"/>';
const svg = (art,box='0 0 1024 1024')=>'<svg xmlns="http://www.w3.org/2000/svg" viewBox="'+box+'">'+grad+art+'</svg>';
function png(file,source,width,opaque=false) {
  const img = new Resvg(source,{fitTo:{mode:'width',value:width}}).render();
  if(!opaque) return write(file,img.asPng());
  // App icons require RGB data, without an alpha channel.
  const zlib = require('node:zlib');
  const rgba = img.pixels;
  const rgb = Buffer.alloc(img.height*(1+3*img.width));
  for(let y=0;y<img.height;y++) for(let x=0;x<img.width;x++){
    const i=4*(y*img.width+x), j=y*(3*img.width+1)+1+x*3;
    if(rgba[i+3]!==255) throw new Error('Opaque background required');
    rgb[j]=rgba[i];rgb[j+1]=rgba[i+1];rgb[j+2]=rgba[i+2];
  }
  const u32=n=>{const b=Buffer.alloc(4); b.writeUInt32BE(n>>>0);return b;};
  function chunk(type,data) {
    const raw=Buffer.concat([Buffer.from(type),data]);
    let crc=0xffffffff;
    for(const byte of raw){
      crc^=byte;
      for(let k=0;k<8;k++) crc=(crc>>>1)^((crc&1)?0xedb88320:0);
    }
    return Buffer.concat([u32(data.length),raw,u32(~crc)]);
  }
  write(file,Buffer.concat([Buffer.from('89504e470d0a1a0a','hex'),
    chunk('IHDR',Buffer.concat([u32(img.width),u32(img.height),Buffer.from([8,2,0,0,0])])),
    chunk('IDAT',zlib.deflateSync(rgb,{level:9})),chunk('IEND',Buffer.alloc(0))]));
}
const app='Examples/CellUseDemo/', cat=app+'App.xcassets/', shared='Examples/SharedBrand/Brand.xcassets/';
const icon=svg('<rect width="1024" height="1024" fill="url(#base)"/>'+gem);
png(cat+'AppIcon.appiconset/Skydive.png',icon,1024,true);
png(cat+'LaunchBloom.imageset/bloom.png',svg(gem),900);
png(cat+'LaunchSky.imageset/sky.png',svg('<rect width="430" height="932" fill="url(#sky)"/>','0 0 430 932'),1290);
png(app+'SkydiveHero.png',svg(gem),1024);
png(shared+'SkydiveIcon.imageset/Icon.png',svg(gem),192);
write(shared+'SkydiveMark.imageset/SkydiveMark.svg','<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><path fill-rule="evenodd" d="'+outer+' '+kite+'"/></svg>\n');
png('Docs/Brand/icon.png',icon,280);
