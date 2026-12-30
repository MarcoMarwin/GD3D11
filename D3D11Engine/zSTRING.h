#pragma once
#include "pch.h"
#include "GothicMemoryLocations.h"
#include "zAllocator.h"

class zSTRING {
public:
    zSTRING() {
        reinterpret_cast<void( __fastcall* )( zSTRING* )>( GothicMemoryLocations::zSTRING::ConstructorEmptyPtr )( this );
    }
    zSTRING( const char* str ) {
        reinterpret_cast<void( __fastcall* )(zSTRING*, int, const char*)>(GothicMemoryLocations::zSTRING::ConstructorCharPtr)(this, 0, str);
    }

    zSTRING( const zSTRING& other )
        : zSTRING( other.ToChar() ) {}

    zSTRING& operator=( const zSTRING& other ) {
        if ( this == &other ) {
            return *this;
        }
        if constexpr ( GothicMemoryLocations::zSTRING::OperatorAssignString != 0 ) {
            return *reinterpret_cast<zSTRING*( __fastcall* )(zSTRING*, int, const zSTRING*)>(GothicMemoryLocations::zSTRING::OperatorAssignString)(this, 0, &other);
        } else {
            return *this;
        }
    }

    zSTRING& operator=( const char* str ) {
        if constexpr ( GothicMemoryLocations::zSTRING::OperatorAssignCharPtr != 0 ) {
            return *reinterpret_cast<zSTRING*( __fastcall* )(zSTRING*, int, const char*)>(GothicMemoryLocations::zSTRING::OperatorAssignCharPtr)(this, 0, str);
        } else {
            return *this;
        }
    }

    ~zSTRING() {
        reinterpret_cast<void( __fastcall* )(zSTRING*)>(GothicMemoryLocations::zSTRING::DestructorCharPtr)(this);
    }

    static void* operator new(std::size_t count) {
        return zAllocator::zNew( std::max( count, sizeof( zSTRING ) ) );
    }

    static void operator delete(void* ptr) {
        zAllocator::zFree(ptr);
    }

    void Delete() {
        // no-op, as we have a proper destructor now.
        // reinterpret_cast<void( __fastcall* )( zSTRING* )>( GothicMemoryLocations::zSTRING::DestructorCharPtr )( this );
    }

    const char* ToChar() const {
        return _dataPtr ? _dataPtr : "";
    }

    size_t Length() const
    {
        return length;
    }

private:
    void* _vtblString;
    void* _unknwn;
    //---
    char* _dataPtr;
    size_t length;
    size_t reserved;
};
