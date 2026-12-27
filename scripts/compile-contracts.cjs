const fs=require('node:fs'),path=require('node:path'),solc=require('solc');
const root=path.resolve(__dirname,'..');
function compile(){
 const sources={}; for(const name of fs.readdirSync(path.join(root,'contracts')).filter(x=>x.endsWith('.sol')))sources['contracts/'+name]={content:fs.readFileSync(path.join(root,'contracts',name),'utf8')};
 const output=JSON.parse(solc.compile(JSON.stringify({language:'Solidity',sources,settings:{optimizer:{enabled:true,runs:200},evmVersion:'shanghai',viaIR:true,outputSelection:{'*':{'*':['abi','evm.bytecode.object','evm.deployedBytecode.object']}}}}),{import:p=>{for(const file of [path.join(root,p),path.join(root,'node_modules',p)])if(fs.existsSync(file))return {contents:fs.readFileSync(file,'utf8')};return {error:'Missing import '+p}}}));
 const errors=(output.errors||[]).filter(e=>e.severity==='error');if(errors.length)throw Error(errors.map(e=>e.formattedMessage).join('\n'));return output.contracts;
}
if(require.main===module){const artifacts=compile();for(const [file,contracts] of Object.entries(artifacts))if(file.startsWith('contracts/'))for(const [name,a] of Object.entries(contracts))console.log(name, a.evm.deployedBytecode.object.length/2+' bytes');}
module.exports={compile};
