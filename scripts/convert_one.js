/**
 * Editor-side script executed inside EasyEDA Pro / JLCEDA Pro via:
 *   <lceda-pro|easyeda-pro> invoke --session <id> --code-file convert_one.js --args '<json>'
 *
 * 100% cross-platform (Windows / macOS / Linux).
 *
 * Supported actions (__CLI__.args.action):
 *   1. "env":
 *      Return editor runtime version, edition paths (edaPath, projectsPaths).
 *   2. "import_and_export":
 *      Import an external EDA project (single file/zip or paired SCH + PCB) into a local
 *      .eprj3 folder project, open it, wait for project tree ready, and export .epro2.
 *   3. "verify_cbb":
 *      Read a staged .epro2 file, verify extractProjectInfo(), and optionally re-import it
 *      into a temporary folder to verify paired Board (schematic + pcb) integrity.
 */
const args = __CLI__.args || {};
const action = args.action || 'import_and_export';

async function safeCall(fn) {
  try {
    return { ok: true, value: await fn() };
  } catch (e) {
    return { ok: false, error: String(e && e.message ? e.message : e) };
  }
}

async function readCleanFile(absPath, cleanName, mime) {
  const f = await eda.sys_FileSystem.readFileFromFileSystem(absPath);
  if (!f) {
    throw new Error(`readFileFromFileSystem returned undefined: ${absPath}`);
  }
  const buf = await f.arrayBuffer();
  return new File([buf], cleanName, { type: mime || 'application/octet-stream' });
}

if (action === 'env') {
  return {
    version: eda.sys_Environment.getEditorCurrentVersion(),
    isClient: eda.sys_Environment.isClient(),
    isHalfOffline: eda.sys_Environment.isHalfOfflineMode(),
    edaPath: await safeCall(() => eda.sys_FileSystem.getEdaPath()),
    projectsPaths: await safeCall(() => eda.sys_FileSystem.getProjectsPaths()),
  };
}

if (action === 'import_and_export') {
  const out = { id: args.projectId, mode: args.importMode || 'paired' };
  const fileType = args.fileType || undefined;
  const isAltiumLike = fileType === 'Altium Designer' || fileType === 'Protel';

  const importOpts = isAltiumLike
    ? {
        importOption: 'ImportDocument',
        boardOutlineSource: 'keepout',
        viaSolderMaskExpansion: 'cover',
        schematicObjectStyle: 'system',
        associateFootprint: true,
        associate3DModel: true,
      }
    : {
        importOption: 'ImportDocument',
        associateFootprint: true,
        associate3DModel: true,
      };

  const saveToNew = {
    operation: 'Offline Client Local Path',
    folderPath: args.eprj3ParentFolder,
    fileFormat: 'eprj3',
  };

  let imported = null;

  if (args.importMode === 'single' && args.primaryPath && args.primaryName) {
    const mime = args.primaryName.toLowerCase().endsWith('.zip')
      ? 'application/zip'
      : 'application/octet-stream';
    const primaryFile = await readCleanFile(args.primaryPath, args.primaryName, mime);
    imported = await eda.sys_FileManager.importProjectByProjectFile(
      primaryFile,
      fileType,
      importOpts,
      saveToNew
    );
    if (!imported || !imported.uuid) {
      throw new Error(`Import returned empty for ${args.primaryName} (fileType=${fileType || 'auto'})`);
    }
    out.importedPrimary = imported;
  } else {
    // Paired mode: import SCH first (or PCB alone if SCH missing), then import PCB into Existing Project
    if (args.schPath && args.schName) {
      const schFile = await readCleanFile(args.schPath, args.schName);
      imported = await eda.sys_FileManager.importProjectByProjectFile(
        schFile,
        fileType,
        importOpts,
        saveToNew
      );
      if (!imported || !imported.uuid) {
        throw new Error(`SCH import returned empty for ${args.schName} (fileType=${fileType || 'auto'})`);
      }
      out.importedSch = imported;

      if (args.pcbPath && args.pcbName) {
        const pcbFile = await readCleanFile(args.pcbPath, args.pcbName);
        const pcbType = args.pcbFileType || fileType;
        const pcbRes = await eda.sys_FileManager.importProjectByProjectFile(
          pcbFile,
          pcbType,
          importOpts,
          {
            operation: 'Existing Project',
            existingProjectUuid: imported.uuid,
          }
        );
        if (!pcbRes || !pcbRes.uuid) {
          throw new Error(`PCB import returned empty for ${args.pcbName} (fileType=${pcbType || 'auto'})`);
        }
        out.importedPcb = pcbRes;
      }
    } else if (args.pcbPath && args.pcbName) {
      const pcbFile = await readCleanFile(args.pcbPath, args.pcbName);
      const pcbType = args.pcbFileType || fileType;
      imported = await eda.sys_FileManager.importProjectByProjectFile(
        pcbFile,
        pcbType,
        importOpts,
        saveToNew
      );
      if (!imported || !imported.uuid) {
        throw new Error(`PCB-only import returned empty for ${args.pcbName} (fileType=${pcbType || 'auto'})`);
      }
      out.importedPcb = imported;
    } else {
      throw new Error('Neither primaryPath, schPath, nor pcbPath was provided');
    }
  }

  // Open project, wait for ready, and export .epro2
  const opened = await eda.dmt_Project.openProject(imported.uuid);
  if (!opened) {
    throw new Error(`openProject returned false for uuid=${imported.uuid}`);
  }
  await eda.dmt_Project.waitForReady(imported.uuid, 60000);

  const epro2 = await eda.sys_FileManager.getProjectFile(args.projectId, undefined, 'epro2');
  if (!epro2) {
    throw new Error(`getProjectFile returned undefined for ${args.projectId}`);
  }
  const saved = await eda.sys_FileSystem.saveFileToFileSystem(args.outputEpro2, epro2);
  if (!saved) {
    throw new Error(`saveFileToFileSystem returned false for ${args.outputEpro2}`);
  }

  out.epro2 = {
    name: epro2.name,
    size: epro2.size,
    path: args.outputEpro2,
    info: await eda.sys_FileManager.extractProjectInfo(epro2),
  };
  return out;
}

if (action === 'verify_cbb') {
  const cbbFile = await readCleanFile(args.cbbPath, args.cbbName, 'application/zip');
  const info = await eda.sys_FileManager.extractProjectInfo(cbbFile);
  const res = { extractProjectInfo: info };

  if (args.reimpFolder) {
    const reimp = await eda.sys_FileManager.importProjectByProjectFile(
      cbbFile,
      args.proFileType || 'JLCEDA Pro',
      undefined,
      {
        operation: 'Offline Client Local Path',
        folderPath: args.reimpFolder,
        fileFormat: 'eprj3',
      }
    );
    res.reimported = reimp;
    if (reimp && reimp.uuid) {
      await eda.dmt_Project.openProject(reimp.uuid);
      await eda.dmt_Project.waitForReady(reimp.uuid, 60000);
      const boards = await eda.dmt_Board.getAllBoardsInfo();
      res.boards = (boards || []).map((b) => ({
        name: b.name,
        uuid: b.uuid,
        hasSchematic: Boolean(b.schematic),
        schPages: b.schematic && Array.isArray(b.schematic.page) ? b.schematic.page.length : 0,
        hasPcb: Boolean(b.pcb),
      }));
    }
  }
  return res;
}

throw new Error(`Unsupported action: ${action}`);
