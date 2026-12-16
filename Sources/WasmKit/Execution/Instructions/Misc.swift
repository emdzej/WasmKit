/// > Note:
/// <https://webassembly.github.io/spec/core/syntax/instructions.html#variable-instructions>
extension Execution {
    /// `global.get` on a global whose value fits a single 64-bit stack slot.
    ///
    /// The global's shape is fixed by its type, so the translator picks this
    /// handler for every non-`v128` global and the handler is a plain slot copy:
    /// no tag test and no type load. See `globalGetV128` for the wide form.
    mutating func globalGet(sp: Sp, immediate: Instruction.GlobalAndVRegOperand) {
        immediate.global.withValue {
            sp[immediate.reg] = UntypedValue(storage: $0.rawStorage.lo)
        }
    }
    mutating func globalSet(sp: Sp, immediate: Instruction.GlobalAndVRegOperand) {
        immediate.global.withValue {
            $0.rawStorage.lo = sp[immediate.reg].storage
        }
    }
    mutating func globalGetV128(sp: Sp, immediate: Instruction.GlobalAndVRegOperand) {
        immediate.global.withValue {
            let raw = $0.rawStorage
            sp[immediate.reg] = UntypedValue(storage: raw.lo)
            sp[immediate.regHi] = UntypedValue(storage: raw.hi)
        }
    }
    mutating func globalSetV128(sp: Sp, immediate: Instruction.GlobalAndVRegOperand) {
        immediate.global.withValue {
            $0.rawStorage = V128Storage(lo: sp[immediate.reg].storage, hi: sp[immediate.regHi].storage)
        }
    }

    mutating func copyStack(sp: Sp, immediate: Instruction.CopyStackOperand) {
        sp[immediate.dest] = sp[immediate.source]
    }

    /// Both sources are read before either destination is written, which the
    /// translator makes equivalent to two copies in order.
    @inline(__always)
    mutating func copyStack2(sp: Sp, immediate: Instruction.CopyStack2Operand) {
        let value0 = sp[immediate.source0]
        let value1 = sp[immediate.source1]
        sp[immediate.dest0] = value0
        sp[immediate.dest1] = value1
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/instructions.html#reference-instructions>
extension Execution {
    mutating func refNull(sp: Sp, immediate: Instruction.RefNullOperand) {
        // Every hierarchy has the same null.
        sp[immediate.result] = .nullReference
    }
    mutating func refIsNull(sp: Sp, immediate: Instruction.RefIsNullOperand) {
        let value = sp[immediate.value]

        let result: Value
        if value.isNullRef {
            result = .i32(1)
        } else {
            result = .i32(0)
        }
        sp[immediate.result] = UntypedValue(result)
    }
    mutating func refAsNonNull(sp: Sp, immediate: Instruction.RefAsNonNullOperand) throws {
        let value = sp[immediate.value]
        guard !value.isNullRef else {
            throw Trap(.nullReference)
        }
        sp[immediate.result] = value
    }
    mutating func refFunc(sp: Sp, immediate: Instruction.RefFuncOperand) {
        let function = currentInstance(sp: sp).functions[Int(immediate.index)]
        sp[immediate.result] = UntypedValue(.ref(.function(from: function)))
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/instructions.html#numeric-instructions>
extension Execution {
    @inline(__always)
    mutating func const32(sp: Sp, immediate: Instruction.Const32Operand) {
        sp[immediate.result] = UntypedValue(storage32: immediate.value)
    }
    @inline(__always)
    mutating func const64(sp: Sp, immediate: Instruction.Const64Operand) {
        sp[immediate.result] = immediate.value
    }
}

/// > Note:
/// <https://webassembly.github.io/spec/core/exec/instructions.html#parametric-instructions>
extension Execution {
    /// Loads both candidates and selects the value: selecting the register
    /// instead makes the load depend on the condition.
    @inline(__always)
    mutating func select(sp: Sp, immediate: Instruction.SelectOperand) {
        let flag = sp[i32: immediate.condition]
        let onTrue = sp[immediate.onTrue]
        let onFalse = sp[immediate.onFalse]
        sp[immediate.result] = flag != 0 ? onTrue : onFalse
    }
}

/// The wide arithmetic proposal's 128-bit operations, on integers in two `i64` halves.
///
/// Every operand is read before a result is written, as a result may be given the register of
/// an operand.
///
/// > Note: <https://github.com/WebAssembly/wide-arithmetic>
extension Execution {
    @inline(__always)
    mutating func i64Add128(sp: Sp, immediate: Instruction.WideArithmeticOperand) {
        let lhsLow = sp[i64: immediate.lhsLow]
        let lhsHigh = sp[i64: immediate.lhsHigh]
        let rhsLow = sp[i64: immediate.rhsLow]
        let rhsHigh = sp[i64: immediate.rhsHigh]
        let (low, carry) = lhsLow.addingReportingOverflow(rhsLow)
        sp[i64: immediate.resultLow] = low
        sp[i64: immediate.resultHigh] = lhsHigh &+ rhsHigh &+ (carry ? 1 : 0)
    }

    @inline(__always)
    mutating func i64Sub128(sp: Sp, immediate: Instruction.WideArithmeticOperand) {
        let lhsLow = sp[i64: immediate.lhsLow]
        let lhsHigh = sp[i64: immediate.lhsHigh]
        let rhsLow = sp[i64: immediate.rhsLow]
        let rhsHigh = sp[i64: immediate.rhsHigh]
        let (low, borrow) = lhsLow.subtractingReportingOverflow(rhsLow)
        sp[i64: immediate.resultLow] = low
        sp[i64: immediate.resultHigh] = lhsHigh &- rhsHigh &- (borrow ? 1 : 0)
    }

    @inline(__always)
    mutating func i64MulWideS(sp: Sp, immediate: Instruction.MulWideOperand) {
        let lhs = Int64(bitPattern: sp[i64: immediate.lhs])
        let rhs = Int64(bitPattern: sp[i64: immediate.rhs])
        let (high, low) = lhs.multipliedFullWidth(by: rhs)
        sp[i64: immediate.resultLow] = low
        sp[i64: immediate.resultHigh] = UInt64(bitPattern: high)
    }

    @inline(__always)
    mutating func i64MulWideU(sp: Sp, immediate: Instruction.MulWideOperand) {
        let lhs = sp[i64: immediate.lhs]
        let rhs = sp[i64: immediate.rhs]
        let (high, low) = lhs.multipliedFullWidth(by: rhs)
        sp[i64: immediate.resultLow] = low
        sp[i64: immediate.resultHigh] = high
    }
}
