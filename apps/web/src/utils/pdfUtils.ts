export interface InstructionFileMetaLike {
  filename?: string | null;
  file_name?: string | null;
  original_name?: string | null;
  mime_type?: string | null;
  size_bytes?: number | null;
  storage_path?: string | null;
  file_base64?: string | null;
}

export interface AssessmentDocumentMetaLike {
  document_storage_key?: string | null;
  document_filename?: string | null;
  document_mime_type?: string | null;
  document_size_bytes?: number | null;
  instruction_files?: InstructionFileMetaLike[] | null;
}

const NON_PDF_EXTENSIONS = ['.doc', '.docx', '.ppt', '.pptx', '.xls', '.xlsx', '.txt', '.csv', '.zip'];

function extractPathname(input: string): string {
  const withoutHash = input.split('#')[0] || '';
  const withoutQuery = withoutHash.split('?')[0] || '';
  return withoutQuery.trim().toLowerCase();
}

export function isPdfDocument(params: {
  filename?: string | null;
  mimeType?: string | null;
  url?: string | null;
  instructionFiles?: InstructionFileMetaLike[] | null;
}): boolean {
  const firstInst = params.instructionFiles?.[0];
  const candidateNames = [
    params.filename,
    firstInst?.file_name,
    firstInst?.filename,
    firstInst?.original_name,
    params.url ? extractPathname(params.url) : null
  ].filter((v): v is string => typeof v === 'string' && v.trim().length > 0);

  const candidateMimes = [
    params.mimeType,
    firstInst?.mime_type
  ].filter((v): v is string => typeof v === 'string' && v.trim().length > 0);

  if (candidateMimes.some(m => m.toLowerCase().includes('pdf'))) {
    return true;
  }

  for (const rawName of candidateNames) {
    const clean = extractPathname(rawName);
    if (clean.endsWith('.pdf')) {
      return true;
    }
    if (NON_PDF_EXTENSIONS.some(ext => clean.endsWith(ext))) {
      return false;
    }
  }

  // Incomplete metadata or extensionless file: allow PdfViewer to inspect binary %PDF- header
  if (candidateNames.length === 0 || !candidateNames.some(n => extractPathname(n).includes('.'))) {
    return true;
  }

  return false;
}

export function resolveAssessmentDocumentMeta(assessment?: AssessmentDocumentMetaLike | null) {
  if (!assessment) {
    return {
      hasDocument: false,
      filename: null as string | null,
      mimeType: null as string | null,
      sizeBytes: null as number | null,
      isPdf: false
    };
  }

  const firstInst = assessment.instruction_files?.[0];
  const hasDocument = Boolean(
    assessment.document_storage_key ||
    assessment.document_filename ||
    (assessment.instruction_files && assessment.instruction_files.length > 0)
  );
  const filename =
    assessment.document_filename ||
    firstInst?.file_name ||
    firstInst?.filename ||
    firstInst?.original_name ||
    null;
  const mimeType = assessment.document_mime_type || firstInst?.mime_type || null;
  const sizeBytes = assessment.document_size_bytes ?? firstInst?.size_bytes ?? null;
  const isPdf = hasDocument && isPdfDocument({
    filename,
    mimeType,
    instructionFiles: assessment.instruction_files
  });

  return {
    hasDocument,
    filename,
    mimeType,
    sizeBytes,
    isPdf
  };
}
