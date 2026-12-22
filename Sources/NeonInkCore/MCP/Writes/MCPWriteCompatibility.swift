// Preserve existing MCP source and wire contracts while both writers use the same Core types.
public typealias MCPWriteOperation = DocumentWriteOperation
public typealias MCPWriteLimits = DocumentWriteLimits
public typealias MCPWriteDiff = DocumentWriteDiff
public typealias MCPWriteResult = DocumentWriteResult
public typealias MCPWriteConflictReason = DocumentWriteConflictReason
public typealias MCPWriteConflict = DocumentWriteConflict
public typealias MCPWriteError = DocumentWriteError
typealias MCPWritePathGuard = DocumentWritePathGuard
typealias MCPWriteLockDirectory = DocumentWriteLockDirectory
typealias MCPWriteFileLock = DocumentWriteFileLock
typealias MCPWriteHooks = DocumentWriteHooks
