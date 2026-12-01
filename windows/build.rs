//! 将 assets/icon.ico 直接打包为 Windows COFF (.rsrc) 目标文件并链接到 PCRemote.exe。
//! 纯 Rust 实现，零外部依赖、无需 rc.exe / windres，在 Windows 与 macOS (cargo-zigbuild) 上均可直接编译。

use std::env;
use std::fs;
use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-changed=assets/icon.ico");
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }

    let arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let (machine, reloc_type): (u16, u16) = match arch.as_str() {
        "x86_64" => (0x8664, 0x0003),  // IMAGE_FILE_MACHINE_AMD64, IMAGE_REL_AMD64_ADDR32NB
        "x86" => (0x014C, 0x0007),     // IMAGE_FILE_MACHINE_I386, IMAGE_REL_I386_DIR32NB
        "aarch64" => (0xAA64, 0x0002), // IMAGE_FILE_MACHINE_ARM64, IMAGE_REL_ARM64_ADDR32NB
        _ => return,
    };

    let ico = fs::read("assets/icon.ico").expect("读取 assets/icon.ico 失败");
    let obj = build_icon_coff(&ico, machine, reloc_type);

    let out = PathBuf::from(env::var("OUT_DIR").unwrap()).join("pc_remote_icon.o");
    fs::write(&out, obj).expect("写入资源目标文件失败");
    println!("cargo:rustc-link-arg-bin=PCRemote={}", out.display());
}

fn push_u16(buf: &mut Vec<u8>, v: u16) {
    buf.extend_from_slice(&v.to_le_bytes());
}

fn push_u32(buf: &mut Vec<u8>, v: u32) {
    buf.extend_from_slice(&v.to_le_bytes());
}

fn read_u16(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes([b[off], b[off + 1]])
}

fn read_u32(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

fn push_res_dir(buf: &mut Vec<u8>, id_entries: u16) {
    push_u32(buf, 0); // Characteristics
    push_u32(buf, 0); // TimeDateStamp
    push_u16(buf, 0); // MajorVersion
    push_u16(buf, 0); // MinorVersion
    push_u16(buf, 0); // NumberOfNamedEntries
    push_u16(buf, id_entries);
}

fn build_icon_coff(ico: &[u8], machine: u16, reloc_type: u16) -> Vec<u8> {
    assert!(ico.len() >= 6 && read_u16(ico, 0) == 0 && read_u16(ico, 2) == 1, "无效的 ICO 文件");
    let count = read_u16(ico, 4) as usize;
    assert!(count > 0 && ico.len() >= 6 + count * 16, "ICO 条目不完整");

    // 构造 RT_GROUP_ICON 数据（GRPICONDIR + count * GRPICONDIRENTRY）
    let mut grp = Vec::with_capacity(6 + count * 14);
    push_u16(&mut grp, 0);
    push_u16(&mut grp, 1);
    push_u16(&mut grp, count as u16);

    let mut images: Vec<&[u8]> = Vec::with_capacity(count);
    for i in 0..count {
        let e = 6 + i * 16;
        let bytes_in_res = read_u32(ico, e + 8) as usize;
        let img_off = read_u32(ico, e + 12) as usize;
        assert!(img_off + bytes_in_res <= ico.len(), "ICO 图像数据越界");
        images.push(&ico[img_off..img_off + bytes_in_res]);

        grp.extend_from_slice(&ico[e..e + 12]);
        push_u16(&mut grp, (i + 1) as u16); // nId 对应 RT_ICON ID 1..=count
    }

    // 预计算 .rsrc 三级目录偏移：
    //   Root dir (2 entries: RT_ICON=3, RT_GROUP_ICON=14)
    //   RT_ICON name dir (count entries: 1..=count)
    //   RT_GROUP_ICON name dir (1 entry: 1)
    //   count + 1 lang dirs (各 1 entry: 0x0409)
    //   count + 1 data entries (各 16 bytes)
    //   payload bytes (4-byte aligned)
    let root_dir_off = 0usize;
    let root_dir_sz = 16 + 2 * 8;

    let icon_name_dir_off = root_dir_off + root_dir_sz;
    let icon_name_dir_sz = 16 + count * 8;

    let grp_name_dir_off = icon_name_dir_off + icon_name_dir_sz;
    let grp_name_dir_sz = 16 + 8;

    let total_res = count + 1;
    let lang_dirs_off = grp_name_dir_off + grp_name_dir_sz;
    let lang_dir_sz = 16 + 8;

    let data_entries_off = lang_dirs_off + total_res * lang_dir_sz;
    let data_entry_sz = 16usize;

    let mut payload_off = (data_entries_off + total_res * data_entry_sz + 3) & !3;
    let mut payload_offsets = Vec::with_capacity(total_res);
    let mut payload_slices: Vec<&[u8]> = Vec::with_capacity(total_res);
    for img in &images {
        payload_offsets.push(payload_off);
        payload_slices.push(img);
        payload_off = (payload_off + img.len() + 3) & !3;
    }
    payload_offsets.push(payload_off);
    payload_slices.push(&grp);

    let mut rsrc = Vec::with_capacity(payload_off + grp.len() + 4);

    // 1. Root directory
    push_res_dir(&mut rsrc, 2);
    push_u32(&mut rsrc, 3); // RT_ICON
    push_u32(&mut rsrc, 0x8000_0000 | icon_name_dir_off as u32);
    push_u32(&mut rsrc, 14); // RT_GROUP_ICON
    push_u32(&mut rsrc, 0x8000_0000 | grp_name_dir_off as u32);

    // 2. RT_ICON name directory
    push_res_dir(&mut rsrc, count as u16);
    for i in 0..count {
        push_u32(&mut rsrc, (i + 1) as u32);
        push_u32(&mut rsrc, 0x8000_0000 | (lang_dirs_off + i * lang_dir_sz) as u32);
    }

    // 3. RT_GROUP_ICON name directory
    push_res_dir(&mut rsrc, 1);
    push_u32(&mut rsrc, 1);
    push_u32(&mut rsrc, 0x8000_0000 | (lang_dirs_off + count * lang_dir_sz) as u32);

    // 4. Language directories
    for i in 0..total_res {
        push_res_dir(&mut rsrc, 1);
        push_u32(&mut rsrc, 0x0409); // en-US
        push_u32(&mut rsrc, (data_entries_off + i * data_entry_sz) as u32);
    }

    // 5. Data entries + 记录 COFF 重定位位置
    let mut relocs = Vec::with_capacity(total_res);
    for i in 0..total_res {
        let entry_off = rsrc.len() as u32;
        relocs.push(entry_off);
        push_u32(&mut rsrc, payload_offsets[i] as u32); // 链接时由 ADDR32NB 加上 .rsrc RVA
        push_u32(&mut rsrc, payload_slices[i].len() as u32);
        push_u32(&mut rsrc, 0);
        push_u32(&mut rsrc, 0);
    }

    // 6. Payloads
    for (i, data) in payload_slices.iter().enumerate() {
        while rsrc.len() < payload_offsets[i] {
            rsrc.push(0);
        }
        rsrc.extend_from_slice(data);
    }
    while rsrc.len() % 4 != 0 {
        rsrc.push(0);
    }

    // 组装 COFF 对象文件
    let raw_data_ptr = 20u32 + 40u32;
    let reloc_ptr = raw_data_ptr + rsrc.len() as u32;
    let symtab_ptr = reloc_ptr + (relocs.len() * 10) as u32;

    let mut coff = Vec::with_capacity(symtab_ptr as usize + 18 + 4);

    // IMAGE_FILE_HEADER (20 bytes)
    push_u16(&mut coff, machine);
    push_u16(&mut coff, 1); // NumberOfSections
    push_u32(&mut coff, 0); // TimeDateStamp
    push_u32(&mut coff, symtab_ptr);
    push_u32(&mut coff, 1); // NumberOfSymbols
    push_u16(&mut coff, 0); // SizeOfOptionalHeader
    push_u16(&mut coff, 0); // Characteristics

    // IMAGE_SECTION_HEADER (40 bytes)
    coff.extend_from_slice(b".rsrc\0\0\0");
    push_u32(&mut coff, 0); // VirtualSize
    push_u32(&mut coff, 0); // VirtualAddress
    push_u32(&mut coff, rsrc.len() as u32);
    push_u32(&mut coff, raw_data_ptr);
    push_u32(&mut coff, reloc_ptr);
    push_u32(&mut coff, 0); // PointerToLinenumbers
    push_u16(&mut coff, relocs.len() as u16);
    push_u16(&mut coff, 0); // NumberOfLinenumbers
    push_u32(&mut coff, 0x4000_0040); // IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ

    // .rsrc section bytes
    coff.extend_from_slice(&rsrc);

    // IMAGE_RELOCATION entries (10 bytes each)
    for va in relocs {
        push_u32(&mut coff, va);
        push_u32(&mut coff, 0); // Symbol index 0 (".rsrc")
        push_u16(&mut coff, reloc_type);
    }

    // IMAGE_SYMBOL (18 bytes) for ".rsrc"
    coff.extend_from_slice(b".rsrc\0\0\0");
    push_u32(&mut coff, 0); // Value
    push_u16(&mut coff, 1); // SectionNumber (1-based)
    push_u16(&mut coff, 0); // Type
    coff.push(3);           // IMAGE_SYM_CLASS_STATIC
    coff.push(0);           // NumberOfAuxSymbols

    // Empty string table (size = 4)
    push_u32(&mut coff, 4);

    coff
}
