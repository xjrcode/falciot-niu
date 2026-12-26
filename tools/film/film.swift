// Draws the film: the mosaic of the cover, the take with its captions and a drawn pointer, and the closing card.
//   film <folder with icon.png> <ca|es|en> <50|1>     50: Niu-Global-50s-<lang>.mp4; 1: only the cover, Mosaic-<lang>.png
// Reads take-<lang>.mp4 from the current folder. What to change where is in README.md.
import AppKit
import AVFoundation
import CoreText

let lang = ["ca","es"].first(where:CommandLine.arguments.contains) ?? "en"
func tr<T>(_ ca:T,_ es:T,_ en:T)->T {lang=="ca" ? ca : lang=="es" ? es : en}
let fps = 30, width = 1920, height = 1080
let folder = CommandLine.arguments[1]
func pic(_ name:String)->CGImage {
 let src = CGImageSourceCreateWithURL(URL(fileURLWithPath:folder+"/"+name+".png") as CFURL,nil)!
 return CGImageSourceCreateImageAtIndex(src,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary)!
}
let icon = pic("icon")
func rgb(_ n:Int,_ a:Double=1)->CGColor { CGColor(red: Double(n>>16)/255, green:Double(n>>8&255)/255,blue:Double(n&255)/255,alpha:a) }
func smooth(_ x:Double)->Double { let p=max(0,min(1,x)); return p*p*(3-2*p) }
func box(_ c:CGContext,_ x:Double,_ y:Double,_ w:Double,_ h:Double,_ r:Double)->CGPath {CGPath(roundedRect:CGRect(x:x,y:1080-y-h,width:w,height:h),cornerWidth:r,cornerHeight:r,transform:nil)}
func put(_ c:CGContext,_ im:CGImage,_ x:Double,_ y:Double,_ w:Double,_ h:Double){c.draw(im,in:CGRect(x:x,y:1080-y-h,width:w,height:h))}
func txt(_ c:CGContext,_ s:String,_ x:Double,_ baseline:Double,_ size:Double,_ color:Int,_ weight:NSFont.Weight = .medium,_ align:Double=0,_ maxWidth:Double=1750){
 let f=NSFont.systemFont(ofSize:size,weight:weight)
 let line=CTLineCreateWithAttributedString(NSAttributedString(string:s,attributes:[.font:f,.foregroundColor:NSColor(cgColor:rgb(color))!,.kern:-size*0.022]))
 let w=CTLineGetTypographicBounds(line,nil,nil,nil)
 if w>maxWidth {txt(c,s,x,baseline,size*maxWidth/w,color,weight,align,maxWidth+1);return}
 c.textMatrix = .identity;c.textPosition=CGPoint(x:x-align*w,y:1080-baseline)
 CTLineDraw(line,c)
}
let space=CGColorSpaceCreateDeviceRGB()
func canvas(_ data:UnsafeMutableRawPointer?,_ stride:Int)->CGContext{
 CGContext(data:data,width:width,height:height,bitsPerComponent:8,bytesPerRow:stride,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
}
let base=canvas(nil,width*4)
let grad=CGGradient(colorsSpace:space,colors:[rgb(0xfff9f0),rgb(0xffe1b5),rgb(0xff9750)] as CFArray,locations:[0,0.64,1])!
base.drawLinearGradient(grad,start:CGPoint(x:120,y:1060),end:CGPoint(x:1540,y:0),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
for n in 0..<38 {
 let k=Double(n)
 base.move(to:CGPoint(x:0,y:250+k*12))
 base.addCurve(to:CGPoint(x:1920,y:400+k*11),control1:CGPoint(x:660,y:900-k*9),control2:CGPoint(x:1300,y:-410+k*12))
 base.setStrokeColor(rgb(0xffffff,0.44));base.setLineWidth(1.7);base.strokePath()
}
let bg=base.makeImage()!
let ink=0x291e1a
import VideoToolbox
final class Clip {
 let reader:AVAssetReader
 let output:AVAssetReaderTrackOutput
 var next:CMSampleBuffer?
 var last:CGImage?
 init(_ file:String) {
 let a=AVURLAsset(url:URL(fileURLWithPath:file+".mp4"))
 reader=try! AVAssetReader(asset:a)
 output=AVAssetReaderTrackOutput(track:a.tracks(withMediaType:.video).first!,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
 output.alwaysCopiesSampleData=false
 reader.add(output);precondition(reader.startReading());next=output.copyNextSampleBuffer()
 }
 func get(_ t:Double)->CGImage {
 while let sample=next, last==nil || sample.presentationTimeStamp.seconds <= t+0.012 {
 var im:CGImage?
 VTCreateCGImageFromCVPixelBuffer(sample.imageBuffer!,options:nil,imageOut:&im)
 last=im!
 next=output.copyNextSampleBuffer()
 }
 return last!
 }
}
let seconds=Int(CommandLine.arguments[3])!
// Every time in this file is a second of the film, as in Story.swift: the take starts where the cover ends.
let intro=4.5, closing=47.0
let take=Clip("take-"+lang)
func overview(_ c:CGContext,_ t:Double){
 func rect(_ x:Double,_ y:Double,_ w:Double,_ h:Double,_ r:Double,_ col:Int,_ a:Double=1){
 c.addPath(box(c,x,y,w,h,r));c.setFillColor(rgb(col,a));c.fillPath()
 }
 func tile(_ x:Double,_ y:Double,_ w:Double,_ h:Double,_ top:Int,_ bottom:Int){
 c.saveGState();c.addPath(box(c,x,y,w,h,42));c.clip()
 c.drawLinearGradient(CGGradient(colorsSpace:space,colors:[rgb(top),rgb(bottom)] as CFArray,locations:[0,1])!,start:CGPoint(x:x,y:1080-y),end:CGPoint(x:x+w,y:1080-y-h),options:[])
 c.restoreGState()
 }
 func label(_ x:Double,_ y:Double,_ title:String,_ col:Int=0x19191c,_ size:Double=50,_ width:Double=486){
 txt(c,title,x,y,size,col,.semibold,0.5,width)
 }
 rect(0,0,1920,1080,0,0xeff0f3)
 let white=0xffffff
 tile(32,32,452,262,0x142440,0x204981)
 tile(500,32,452,262,white,white)
 tile(968,32,452,262,0x123828,0x006947)
 tile(1436,32,452,262,0xeeeaff,0xd7ccff)
 tile(32,310,452,235,white,white)
 tile(32,561,452,235,0x242632,0x10111a)
 tile(500,310,920,486,0xfffcf6,0xffd49f)
 tile(1436,310,452,235,white,white)
 tile(1436,561,452,235,0xe2f3ff,0xb7e1ff)
 put(c,icon,854,321,212,212)
 label(960,595,"Niu",ink,94)
 label(960,658,tr("Client de bases de dades per a Mac","Cliente de bases de datos para Mac","A database client for Mac"),ink,47,830)
 label(960,716,tr("15 orígens de dades, gratuït i de codi obert","15 orígenes de datos, gratuito y de código abierto","15 data sources, free and open source"),0x763915,38,840)
 label(960,762,tr("Ni registre ni telemetria","Sin registro ni telemetría","No sign-up. No telemetry."),0x763915,36,840)
 label(258,253,tr("Mapa de l’esquema","Mapa del esquema","Schema map"),white,38,421)
 c.saveGState();c.translateBy(x:64,y:383);c.scaleBy(x:0.63,y:0.63)
 let blue=0x75c7ff
 for i in 0..<2 {
 let x=199+Double(i)*160,y=i==0 ? 240.0:182.0
 let dy=i==0 ? -58.0:58.0
 c.move(to:CGPoint(x:x,y:1080-y));c.addCurve(to:CGPoint(x:x+56,y:1080-y-dy),control1:CGPoint(x:x+28,y:1080-y),control2:CGPoint(x:x+28,y:1080-y-dy));c.setLineWidth(4);c.setStrokeColor(rgb(blue));c.strokePath()
 let p=(t*0.68+Double(i)*0.5).truncatingRemainder(dividingBy:1)
 rect(x+56*(1.5*p-1.5*p*p+p*p*p)-8,y+dy*smooth(p)-8,16,16,8,0xffffff)
 }
 for i in 0..<3 {
 let x=95+Double(i)*160,y=i==1 ? 116.0:174.0
 rect(x,y,104,132,15,blue)
 rect(x+3,y+32,98,97,11,0x162f52)
 for j in 0..<3 {rect(x+15,y+48+Double(j)*25,j==1 ? 49:73,8,4,0xc3e6ff,0.85)}
 }
 c.restoreGState()
 label(726,146,"Global SQL",0x252432,66,417)
 label(726,205,tr("Una consulta a","Una consulta a","One query across"),0x7140cb,34)
 label(726,247,tr("diverses bases de dades","varias bases de datos","multiple databases"),0x7140cb,34,410)
 label(1194,112,"MongoDB",white,52)
 rect(1012,144,364,108,19,0x062b25)
 label(1194,188,"{ order_id: 1006,",0x8fffc6,32)
 label(1194,229,"channel: “App” }",white,32)
 label(1662,254,tr("Pivot i gràfics","Pivot y gráficos","Pivots and charts"),0x3e276f,40)
 for i in 0..<7 {
 let x=1497+Double(i)*48
 let h=[53.0,98,70,128,88,146,110][i]*smooth((t-0.045*Double(i))/0.59)
 rect(x,196-h,36,h,7,0x6445ca)
 rect(x,196-h,36,h*0.34,6,0x9b85fa)
 }
 label(258,383,tr("Cues Bull i BullMQ","Colas Bull y BullMQ","Bull & BullMQ queues"),0x19191c,39,410)
 for i in 0..<9 {
 let k=Double(i), p=(t*2.7).truncatingRemainder(dividingBy:10)
 let col=i==6 ? 0xf98a52 : (k<p ? 0x11a67d:0x9aaabe)
 rect(72+k*42,422,34,46,9,col)
 }
 label(258,512,"Redis",0xaa3138,31)
 label(258,647,tr("SQL sobre API","SQL sobre API","SQL over APIs"),0x9addff,46)
 label(258,707,"GraphQL · OpenAPI",white,32)
 label(258,752,"OData · Business Central",white,31,415)
 label(1662,381,tr("Historial de canvis","Historial de cambios","Change history"),ink,38,414)
 rect(1463,420,167,76,15,0xffeeec)
 rect(1694,420,167,76,15,0xdff6eb)
 label(1546,470,tr("15,49 €","15,49 €","€15.49"),0xb6282e,32)
 rect(1483,459,126,3,1,0xb6282e)
 label(1662,468,"→",ink,35)
 label(1777,470,tr("154,90 €","154,90 €","€154.90"),0x087544,32)
 label(1662,649,tr("Editor SQL","Editor SQL","SQL editor"),0x10385e,44)
 label(1662,705,tr("Autocompleció","Autocompletado","Autocomplete"),0x225579,34)
 label(1662,748,tr("Filtres i consultes desades","Filtros y consultas guardadas","Filters and saved queries"),0x225579,30,410)
 let bottom=[("CSV",tr("Consulta’ls amb SQL","Consúltalos con SQL","Query files with SQL"),0x087454),("SSH + TLS",tr("Connexions segures","Conexiones seguras","Secure connections"),0x1e5ab4),("MCP",tr("Assistents d’IA","Asistentes de IA","AI assistants"),0x7047ad),(tr("Permisos","Permisos","Permissions"),tr("Usuaris i rols","Usuarios y roles","Users and roles"),0x9f4b24),(tr("Còpies de seguretat","Copias de seguridad","Backups"),tr("Desa i restaura","Guarda y restaura","Save and restore"),0x116c85)]
 for (j,a) in bottom.enumerated(){
 let x=32+Double(j)*374.4
 tile(x,812,358.4,236,white,white)
 label(x+179,923,a.0,a.2,47,322)
 label(x+179,981,a.1,0x333443,30,322)
 }
}
func windowButtons(_ c:CGContext) {
 c.saveGState()
 c.translateBy(x:240,y:1000)
 c.scaleBy(x:1440.0/2720,y:-1440.0/2720)   // from here on, pixels of the recording
 c.flush()
 if let pixels=c.data {
  for row in 92..<123 {
   let line=pixels.advanced(by:row*c.bytesPerRow).assumingMemoryBound(to:UInt32.self)
   let sample=line[340]
   for col in 253..<336 {line[col]=sample}
  }
 }
 for (i,pair) in [(0xff6961,0xf64c40),(0xffcc28,0xffb400),(0x28d10e,0x0eb100)].enumerated() {
   let x=52.0+46*Double(i)
   let r=CGRect(x:x-14,y:38,width:28,height:28)
   c.saveGState()
   c.addEllipse(in:r);c.clip()
   let grad=CGGradient(colorsSpace:space,colors:[rgb(pair.1),rgb(pair.0),rgb(pair.1)] as CFArray,locations:[0,0.78,1])!
   c.drawLinearGradient(grad,start:CGPoint(x:x,y:38),end:CGPoint(x:x,y:66),options:[])
   c.setStrokeColor(rgb(0xffffff,0.22));c.setLineWidth(2);c.strokeEllipse(in:r)
   c.restoreGState()
 }
 c.restoreGState()
}
func pointer(_ c:CGContext,_ t:Double){
 typealias P=(Double,Double,Double)
 let from=tr(258.0,274,246), to=tr(333.0,348,318), run=tr(407.0,407,412), pivot=tr(104.6,111,99.5), chart=tr(120.6,127.5,116)
 let keys:[P]=[
 // The map: from, to, along the path, its query.
 (4.5,200,150),(6.4,from,41.7),(6.95,from,41.7),(8.2,to,41.7),(8.65,to,41.7),
 (9.4,107,158),(9.7,107,158),(10.3,170,142),(10.9,233,157),(11.5,296,160),(11.8,296,160),(12.4,380,205),(12.7,380,205),
 // The history, in the sidebar: the slip, Restore, the statement, Apply, the new entry.
 (13.35,40,74.5),(13.65,40,74.5),(14.5,366,80),(15.1,366,80),(15.75,290,260),(16.05,290,260),(16.8,200,99),(17.15,200,99),
 (17.85,306,206),(18.15,306,206),(19.15,150,62.5),(19.7,150,62.5),
 // checkout, in the sidebar: the closed card, its chevron, the objects inside.
 (20.35,36.5,167.5),(20.65,36.5,167.5),(21.3,110,95),(21.9,280,95),(22.2,280,95),(22.85,80,69.4),(23.15,80,69.4),
 (24,290,110),(25.1,290,180),(25.25,290,180),
 // orders of the payments API, in the sidebar: INV-1004 and INV-1006.
 (25.85,33,250),(26.15,33,250),(27.1,171,69),(27.7,171,69),(28.55,171,82.6),(29,171,82.6),
 // Global SQL: the three blocks, Run, the sources, Reus; then the pivot and the bars.
 (29.85,383,8.6),(30.17,383,8.6),(31.07,112,40.7),(31.5,112,40.7),(31.9,112,64.7),(32.2,112,64.7),(32.6,112,79.6),(32.9,112,79.6),
 (33.61,run,26.6),(34.02,run,26.6),(35.09,283,161),(35.58,283,161),(36.46,167,192),(36.75,167,192),(37.5,pivot,268.6),(37.95,pivot,268.6),
 (38.84,104,179),(40.37,104,179),(41.8,chart,268.6),(42.2,chart,268.6),(43.03,120,176),(45,359.5,175.5),(47,359.5,175.5)]
 let i=keys.lastIndex(where:{$0.0<=t}) ?? 0
 let a=keys[i],b=keys[min(keys.count-1,i+1)]
 let k=smooth((t-a.0)/max(b.0-a.0,0.01))
 let x=240+(a.1+(b.1-a.1)*k)*1440/440
 let y=1080-80-(a.2+(b.2-a.2)*k)*900/275
 let alpha=smooth((t-intro)/0.28)*smooth((46.9-t)/0.4)
 c.saveGState();c.translateBy(x:x,y:y)
 c.setFillColor(rgb(0xffb12b,0.14*alpha));c.fillEllipse(in:CGRect(x:-31,y:-31,width:62,height:62))
 var scale=1.0
 for click in [6.8,8.5,13.5,15.9,18,19.3,20.5,23,26,27.2,28.7,30,33.7,37.6,41.9] {
 let p=(t-click)/0.44
 if p>=0 && p<1 {
 let r=13+38*p
 c.setStrokeColor(rgb(0xffae35,alpha*(1-p)));c.setLineWidth(4);c.strokeEllipse(in:CGRect(x:-r,y:-r,width:2*r,height:2*r))
 scale=1-0.18*sin(Double.pi*min(1,p*2))
 }
 }
 c.scaleBy(x:scale,y:scale)
 c.setShadow(offset:CGSize(width:1,height:-3),blur:6,color:rgb(0,0.68*alpha))
 c.move(to:.zero)
 for (xx,yy) in [(0.0,-37.0),(9,-28),(16,-44),(24,-40),(17,-25),(30,-25)]{c.addLine(to:CGPoint(x:xx,y:yy))}
 c.closePath();c.setLineJoin(.round);c.setLineWidth(3.2);c.setFillColor(rgb(0x161611,alpha));c.setStrokeColor(rgb(0xffffff,alpha));c.drawPath(using:.fillStroke);c.restoreGState()
}
func readLine(_ c:CGContext,_ phrase:String,_ elapsed:Double,_ duration:Double) {
 let s=phrase.replacingOccurrences(of:" €",with:" €")
 let f=NSFont.systemFont(ofSize:46,weight:.semibold)
 let line=CTLineCreateWithAttributedString(NSAttributedString(string:s,attributes:[.font:f,.foregroundColor:NSColor(cgColor:rgb(ink))!,.kern:-1.012]))
 let width=CTLineGetTypographicBounds(line,nil,nil,nil)
 let frames=max(9,min(45,Int((Double(s.count-25)*36/37).rounded())+9))
 let progress=min(1,max(0,elapsed*30/Double(frames)))
 if progress<=0 {return}
 c.saveGState()
 c.translateBy(x:960,y:34)
 let scale=min(1,1600/width)
 c.scaleBy(x:scale,y:scale)
 c.translateBy(x:-width/2,y:0)
 let edge = (width+6)*progress-3
 c.setAlpha(smooth((duration-elapsed)/0.18))
 c.saveGState()
 c.clip(to:CGRect(x:-4,y:-20,width:edge+4,height:82))
 c.textMatrix = .identity
 c.textPosition = .zero
 CTLineDraw(line,c)
 c.restoreGState()
 if progress<1 {
   c.setFillColor(rgb(0xc4560a))
   c.fill(CGRect(x:edge+1,y:-7,width:3,height:43))
 }
 c.restoreGState()
}
func render(_ c:CGContext,_ t:Double){
 if t<intro-0.28 { overview(c,t);return }
 if t<intro {overview(c,t);c.setAlpha(smooth((t-intro+0.28)/0.28));c.beginTransparencyLayer(auxiliaryInfo:nil)}
 scene(c,max(t,intro))
 if t<intro {c.endTransparencyLayer()}
}
func scene(_ c:CGContext,_ t:Double){
 c.interpolationQuality = .high
 put(c,bg,0,0,1920,1080)
 if t>=closing {
  let p=smooth((t-closing)/0.48)
  put(c,icon,830,115+32*(1-p),260,260)
  txt(c,"Niu",960,513,148,ink,.bold,0.5)
  txt(c,tr("Client de bases de dades lliure i gratuït per a Mac","Cliente de bases de datos libre y gratuito para Mac","Free, open-source database client for Mac"),960,614,54,ink,.medium,0.5)
  txt(c,tr("Sense registre ni telemetria. Les dades són teves.","Sin registro ni telemetría. Tus datos son tuyos.","No sign-up. No telemetry. Your data is yours."),960,697,44,0x684433,.medium,0.5)
  c.addPath(box(c,534,783,852,108,54));c.setFillColor(rgb(ink));c.fillPath()
  txt(c,"github.com/xjrcode/falciot-niu",960,853,48,0xffffff,.semibold,0.5)
  return
 }
 let im=take.get(t-intro+0.05)
 // One text at a time, under the window: each says what is on screen to someone who has never seen Niu.
 let steps:[(Double,String)] = [
 (intro,tr("Niu dibuixa les taules de la teva base de dades i com s’enllacen.",
 "Niu dibuja las tablas de tu base de datos y cómo se enlazan.",
 "Niu draws the tables of your database and how they connect.")),
 (8.5,tr("Tria dues taules: Niu troba el camí que les uneix i escriu el SQL.",
 "Elige dos tablas: Niu encuentra el camino que las une y escribe el SQL.",
 "Pick two tables: Niu finds the path between them and writes the SQL.")),
 (13.5,tr("Vas escriure 15,49 € per error? Ho tens a l’historial de canvis.",
 "¿Escribiste 15,49 € por error? Lo tienes en el historial de cambios.",
 "Typed €15.49 by mistake? It is in the change history.")),
 (17.1,tr("Revisa el canvi i recupera l’import que hi havia: 154,90 €.",
 "Revisa el cambio y recupera el importe que había: 154,90 €.",
 "Review the change and bring back the right amount: €154.90.")),
 (20.5,tr("A MongoDB, cada targeta resumeix un document. Obre-la i el veus sencer.",
 "En MongoDB, cada tarjeta resume un documento. Ábrela y lo ves entero.",
 "In MongoDB, each card sums up a document. Open it to see it all.")),
 (26,tr("Una API GraphQL s’obre com una taula: factures cobrades i pendents.",
 "Una API GraphQL se abre como una tabla: facturas cobradas y pendientes.",
 "A GraphQL API opens like a table: paid and pending invoices.")),
 (30,tr("Combina SQLite, MongoDB i GraphQL en una sola consulta amb Global SQL.",
 "Combina SQLite, MongoDB y GraphQL en una sola consulta con Global SQL.",
 "Combine SQLite, MongoDB and GraphQL in one query with Global SQL.")),
 (34.3,tr("El resultat: les cinc factures cobrades, amb ciutat i canal.",
 "El resultado: las cinco facturas cobradas, con ciudad y canal.",
 "The result: the five paid invoices, with city and channel.")),
 (37.6,tr("Pivota els resultats i troba el que busques: on has cobrat més?",
 "Pivota los resultados y encuentra lo que buscas: ¿dónde has cobrado más?",
 "Pivot the results to find what you need: where did you earn the most?")),
 (42,tr("En un gràfic ho veus d’un cop d’ull: a Reus, 154,90 €.",
 "En un gráfico lo ves de un vistazo: en Reus, 154,90 €.",
 "A chart shows it at a glance: in Reus, €154.90."))]
 let j=steps.lastIndex(where:{$0.0<=t}) ?? 0
 let step=steps[j], until=j+1<steps.count ? steps[j+1].0 : closing
 put(c,icon,232,3,74,74)
 txt(c,"Niu",314,56,47,ink,.bold)
 let x=240.0,y=80.0,w=1440.0,h=900.0
 c.saveGState()
 let path=box(c,x,y,w,h,26)
 c.setShadow(offset:CGSize(width:0,height:-8),blur:28,color:rgb(0x653419,0.28))
 c.addPath(path);c.setFillColor(rgb(0x202020));c.fillPath()
 c.restoreGState()
 c.saveGState();c.addPath(path);c.clip()
 put(c,im,x,y,w,h)
 windowButtons(c)
 pointer(c,t)
 c.restoreGState()
 c.saveGState()
 readLine(c,step.1,t-step.0,until-step.0)
 c.restoreGState()
}
if seconds==1 {
 let shot=canvas(nil,width*4)
 overview(shot,1.3)
 try NSBitmapImageRep(cgImage:shot.makeImage()!).representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"Mosaic-"+lang+".png"))
 exit(0)
}
let url=URL(fileURLWithPath:"Niu-Global-"+String(seconds)+"s-"+lang+".mp4")
let writer=try AVAssetWriter(outputURL:url,fileType:.mp4)
writer.shouldOptimizeForNetworkUse=true   // it plays before it is all downloaded
// A set quality, not a set bit rate: a film that hardly moves takes about 4 MB instead of 30, and its text stays sharp.
let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:width,AVVideoHeightKey:height,AVVideoCompressionPropertiesKey:[AVVideoQualityKey:0.7,AVVideoMaxKeyFrameIntervalKey:150,AVVideoAllowFrameReorderingKey:true]])
let adapter=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height])
writer.add(input);guard writer.startWriting() else {fatalError(String(describing:writer.error))}
writer.startSession(atSourceTime:.zero)
for i in 0..<(seconds*fps) {
 while !input.isReadyForMoreMediaData {if writer.status == .failed {fatalError(String(describing:writer.error))};Thread.sleep(forTimeInterval:0.005)}
 autoreleasepool {
 var b:CVPixelBuffer?
 CVPixelBufferPoolCreatePixelBuffer(nil,adapter.pixelBufferPool!,&b)
 CVPixelBufferLockBaseAddress(b!,[])
 let c=canvas(CVPixelBufferGetBaseAddress(b!),CVPixelBufferGetBytesPerRow(b!))
 render(c,Double(i)/Double(fps))
 CVPixelBufferUnlockBaseAddress(b!,[])
 if !adapter.append(b!,withPresentationTime:CMTime(value:Int64(i),timescale:Int32(fps))) {fatalError(String(describing:writer.error))}
 }
}
writer.endSession(atSourceTime:CMTime(seconds:Double(seconds),preferredTimescale:30))
input.markAsFinished()
let sem=DispatchSemaphore(value:0);writer.finishWriting{sem.signal()};sem.wait()
print(writer.status.rawValue,writer.error as Any)
