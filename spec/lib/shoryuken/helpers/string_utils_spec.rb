# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Shoryuken::Helpers::StringUtils do
  describe '.constantize' do
    it 'returns a simple constant' do
      expect(described_class.constantize('Object')).to eq(Object)
      expect(described_class.constantize('String')).to eq(String)
      expect(described_class.constantize('Hash')).to eq(Hash)
    end

    it 'returns nested constants' do
      expect(described_class.constantize('Shoryuken::Helpers::StringUtils')).to eq(Shoryuken::Helpers::StringUtils)
      expect(described_class.constantize('Shoryuken::Helpers::AtomicCounter')).to eq(Shoryuken::Helpers::AtomicCounter)
    end

    it 'handles leading double colon' do
      expect(described_class.constantize('::Object')).to eq(Object)
      expect(described_class.constantize('::String')).to eq(String)
      expect(described_class.constantize('::Shoryuken::Helpers::StringUtils')).to eq(Shoryuken::Helpers::StringUtils)
    end

    it 'handles empty string' do
      expect(described_class.constantize('')).to eq(Object)
    end

    it 'handles string with only double colons' do
      expect(described_class.constantize('::')).to eq(Object)
      expect(described_class.constantize('::::')).to eq(Object)
    end

    it 'raises NameError for non-existent constants' do
      expect { described_class.constantize('NonExistentClass') }.to raise_error(NameError)
      expect { described_class.constantize('Shoryuken::NonExistentClass') }.to raise_error(NameError)
      expect { described_class.constantize('NonExistent::AlsoNonExistent') }.to raise_error(NameError)
    end

    it 'raises NameError for partially invalid nested constants' do
      expect { described_class.constantize('Shoryuken::NonExistent::AlsoNonExistent') }.to raise_error(NameError)
    end

    context 'with dynamically defined constants' do
      before do
        stub_const('TempTestClass', Class.new)
        stub_const('TempTestClass::NestedClass', Class.new)
      end

      it 'finds dynamically defined constants' do
        expect(described_class.constantize('TempTestClass')).to eq(TempTestClass)
      end

      it 'finds nested dynamically defined constants' do
        expect(described_class.constantize('TempTestClass::NestedClass')).to eq(TempTestClass::NestedClass)
      end
    end

    context 'with module constants' do
      it 'returns module constants' do
        expect(described_class.constantize('Shoryuken')).to eq(Shoryuken)
        expect(described_class.constantize('Shoryuken::Helpers')).to eq(Shoryuken::Helpers)
      end
    end

    context 'with worker class scenarios' do
      before do
        stub_const('MyApp::EmailWorker', Class.new)
      end

      it 'loads worker classes from string names' do
        worker_class = described_class.constantize('MyApp::EmailWorker')
        expect(worker_class).to eq(MyApp::EmailWorker)
        expect(worker_class.new).to be_an_instance_of(MyApp::EmailWorker)
      end
    end

    context 'edge cases' do
      it 'handles constants with numbers' do
        # Using existing constants that might have numbers
        expect(described_class.constantize('Encoding::UTF_8')).to eq(Encoding::UTF_8)
      end

      it 'is case sensitive' do
        expect { described_class.constantize('object') }.to raise_error(NameError)
        expect { described_class.constantize('STRING') }.to raise_error(NameError)
      end

      it 'handles single character constant names' do
        stub_const('A', Class.new)

        expect(described_class.constantize('A')).to eq(A)
      end
    end

    context 'error messages' do
      it 'provides meaningful error messages' do
        expect { described_class.constantize('NonExistent') }.to raise_error(NameError, /NonExistent/)
      end
    end
  end
end