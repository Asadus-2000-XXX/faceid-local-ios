import Foundation
import CoreGraphics
import UIKit
import CryptoKit
import Security

struct EnrollmentShot {
    let pose: String
    let feature: [Float]
    let photo: Data
}

struct LocalPerson: Codable, Identifiable {
    let id: UUID
    let name: String
    let consent: String
    let added: Date
    let features: [[Float]]
    var lastSeen: Date?
}

final class LocalGallery {
    private let directory: URL
    private let key: SymmetricKey

    init() throws {
        let fm=FileManager.default
        directory=try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            .appendingPathComponent("FaceIDVault",isDirectory:true)
        try fm.createDirectory(at:directory,withIntermediateDirectories:true,
                               attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        var excluded=URLResourceValues()
        excluded.isExcludedFromBackup=true
        var root=directory
        try root.setResourceValues(excluded)
        let query:[String:Any]=[kSecClass as String:kSecClassGenericPassword,
            kSecAttrService as String:"uz.maktab.faceid.vault",kSecAttrAccount as String:"offline-key"]
        var existing:CFTypeRef?
        let status=SecItemCopyMatching(query.merging([kSecReturnData as String:true]){_,new in new} as CFDictionary,&existing)
        if status==errSecSuccess,let data=existing as? Data {
            key=SymmetricKey(data:data)
        } else if status==errSecItemNotFound {
            let fresh=SymmetricKey(size:.bits256)
            let bytes=fresh.withUnsafeBytes {Data($0)}
            let added=SecItemAdd(query.merging([kSecValueData as String:bytes,
                kSecAttrAccessible as String:kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]){_,new in new} as CFDictionary,nil)
            guard added==errSecSuccess else {throw FaceIDError.message("Mahalliy shifrlash kalitini yaratib bo‘lmadi.")}
            key=fresh
        } else {throw FaceIDError.message("Mahalliy baza ochilmadi. Telefonni qulfdan chiqaring.")}
    }

    private func sealed(_ data:Data, label:String) throws -> Data {
        guard let bytes=try AES.GCM.seal(data,using:key,authenticating:Data(label.utf8)).combined else {
            throw FaceIDError.message("Shifrlash bajarilmadi.")
        }
        return bytes
    }

    func list() throws -> [LocalPerson] {
        let rows=try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)
        return try rows.compactMap { folder in
            guard let id=UUID(uuidString:folder.lastPathComponent) else {return nil}
            let encoded=try Data(contentsOf:folder.appendingPathComponent("profile"))
            let doc=try AES.GCM.open(AES.GCM.SealedBox(combined:encoded),using:key,authenticating:Data(id.uuidString.utf8))
            return try JSONDecoder().decode(LocalPerson.self,from:doc)
        }.sorted {$0.added>$1.added}
    }

    func add(name:String,consent:String,shots:[EnrollmentShot]) throws -> LocalPerson {
        guard !name.isEmpty,!consent.isEmpty,shots.count==5,Set(shots.map(\.pose)).count==5,
            shots.allSatisfy({$0.feature.count==128 && $0.feature.allSatisfy(\.isFinite)}) else {
            throw FaceIDError.message("Ism, rozilik va beshta sifatli rakurs kerak.")
        }
        guard try list().count<600 else {throw FaceIDError.message("600 profil chegarasiga yetildi.")}
        let id=UUID()
        let person=LocalPerson(id:id,name:name,consent:consent,added:Date(),features:shots.map(\.feature),lastSeen:nil)
        let tmp=directory.appendingPathComponent("draft-"+id.uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:tmp)}
        try write(person,into:tmp)
        for (index,shot) in shots.enumerated() {
            let label=id.uuidString+"/photo/"+String(index)
            try sealed(shot.photo,label:label).write(to:tmp.appendingPathComponent("photo-"+String(index)),
                                                      options:[.atomic,.completeFileProtection])
        }
        try FileManager.default.moveItem(at:tmp,to:directory.appendingPathComponent(id.uuidString))
        return person
    }

    private func write(_ p:LocalPerson, into folder:URL) throws {
        let data=try sealed(JSONEncoder().encode(p),label:p.id.uuidString)
        try data.write(to:folder.appendingPathComponent("profile"),options:[.atomic,.completeFileProtection])
    }

    func saveLastSeen(_ p: LocalPerson) throws {try write(p,into:directory.appendingPathComponent(p.id.uuidString))}
    func delete(_ id:UUID) throws {try FileManager.default.removeItem(at:directory.appendingPathComponent(id.uuidString))}
}

struct FaceMark: Identifiable {
    let id:Int
    let name:String
    let person:UUID?
    let box:CGRect
    let points:[CGPoint]
    let reason:String
}

final class FaceMatcher {
    private struct Track {
        var box:CGRect
        var person:UUID?
        var last:TimeInterval
        var yaw:Float
        var pitch:Float
        var motion:Float=0
        var votes=0
        var emitUntil:TimeInterval=0
    }
    private var tracks=[Int:Track]()
    private var next=1

    static func vector(_ face:FIDFace)->[Float]? {
        guard let bytes=face.embedding,bytes.count==128*4 else {return nil}
        return (bytes as Data).withUnsafeBytes { data in
            (0..<128).map {data.loadUnaligned(fromByteOffset:$0*4,as:Float.self)}
        }
    }

    static func dot(_ a:[Float],_ b:[Float])->Float {
        guard a.count==128,b.count==128 else{return -1}
        var score:Float=0
        for i in 0..<128{score+=a[i]*b[i]}
        return score
    }

    private func score(_ v:[Float],_ gallery:[LocalPerson])->(LocalPerson,Float,Float)? {
        var best:LocalPerson?;var top:Float = -2;var runner:Float = -2
        for p in gallery {
            let values=p.features.map {Self.dot(v,$0)}.sorted(by: >)
            guard let first=values.first else{continue}
            let score=values.count>1 ? first*0.70+values[1]*0.30:first
            if score>top {runner=top;top=score;best=p}
            else if score>runner {runner=score}
        }
        return best.map {($0,top,top-runner)}
    }

    private func iou(_ a:CGRect,_ b:CGRect)->CGFloat {
        let i=a.intersection(b)
        if i.isNull{return 0}
        return i.width*i.height/max(0.0001,a.width*a.height+b.width*b.height-i.width*i.height)
    }

    func evaluate(_ faces:[FIDFace],depth:DepthMap?,gallery:[LocalPerson],now:TimeInterval)->[FaceMark] {
        let previous=tracks.filter {now-$0.value.last<0.80}
        let matches=faces.map {face in previous.filter {iou($0.value.box,face.bounds)>0.26}.map(\.key)}
        var current=[Int:Track]()
        var marks=[FaceMark]()
        for (index,face) in faces.enumerated() {
            let overlaps=matches[index]
            let reuse=overlaps.count==1 && matches.filter {$0.contains(overlaps[0])}.count==1
            let id=reuse ? overlaps[0]:next
            if !reuse {next+=1}
            let points=face.landmarks.map(\.cgPointValue)
            let signal=depth?.faceShape(face.bounds,points:points) ?? .missing
            let best=Self.vector(face).flatMap {score($0,gallery)}
            let candidate=(best?.1 ?? 0)>=0.54 && (best?.2 ?? 0)>=0.07 ? best?.0.id:nil
            var t=previous[id] ?? Track(box:face.bounds,person:nil,last:now,yaw:face.yaw,pitch:face.pitch)
            if t.person != candidate { t.votes=0;t.motion=0;t.emitUntil=0 }
            t.motion=max(t.motion*0.84,abs(t.yaw-face.yaw)+abs(t.pitch-face.pitch))
            t.yaw=face.yaw;t.pitch=face.pitch;t.box=face.bounds;t.last=now;t.person=candidate

            let spoof=face.liveness>=0 && face.liveness<0.22 || signal == .flat
            let strong=signal == .curved && face.liveness>=0.32 ||
                signal == .missing && face.liveness>=0.86 && t.motion>0.045
            if !spoof && strong && candidate != nil {
                t.votes+=1
                if t.votes>=3 {t.emitUntil=now+0.9}
            } else if spoof || candidate==nil || face.liveness<0.58 {t.votes=0;t.emitUntil=0}
            let known = candidate != nil && t.emitUntil>now && !spoof
            let likely = !spoof && (best?.1 ?? 0)>0.69 && (best?.2 ?? 0)>0.13 && face.liveness>=0.57 && t.motion>0.035
            let name=known ? best!.0.name : (likely ? best!.0.name+"?" : "Noaniq")
            let reason=spoof ? "Tekis tasvir yoki ekran gumoni" : (known ? "Tasdiqlandi" :
                (best==nil ? (gallery.isEmpty ? "Avval odam qo‘shing" : "Yuzni ravshan ko‘rsating") : "Jonlilik tekshirilmoqda"))
            marks.append(FaceMark(id:id,name:name,person:known ? candidate:nil,box:face.bounds,points:points,reason:reason))
            current[id]=t
        }
        tracks=current
        return marks
    }
}
