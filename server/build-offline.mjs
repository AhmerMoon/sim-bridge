import fs from 'node:fs';
import path from 'node:path';
import {createHash} from 'node:crypto';
const dir='build/web';
const core=['/','/index.html','/flutter_bootstrap.js','/main.dart.js','/assets/AssetManifest.bin.json','/assets/AssetManifest.bin','/assets/FontManifest.json',
  '/assets/assets/fonts/DMSans.ttf','/assets/fonts/MaterialIcons-Regular.otf','/assets/packages/cupertino_icons/assets/CupertinoIcons.ttf',
  '/assets/assets/images/logo.png','/icons/Icon-192.png','/icons/Icon-512.png','/favicon.png','/manifest.json',
  '/canvaskit/canvaskit.js','/canvaskit/canvaskit.wasm','/canvaskit/chromium/canvaskit.js','/canvaskit/chromium/canvaskit.wasm'];
const assets=core.filter(file=>file==='/'||fs.existsSync(path.join(dir,file.slice(1))));
const version=createHash('sha256').update(fs.readFileSync(dir+'/main.dart.js')).update(fs.readFileSync(dir+'/index.html')).digest('hex').slice(0,20);
fs.writeFileSync(dir+'/offline-manifest.json',JSON.stringify({version,assets}));
console.log('Offline shell manifest prepared ('+assets.length+' files).');
