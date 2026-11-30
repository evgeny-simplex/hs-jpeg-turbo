module SpngTest where

import Codec.Compression.Zlib qualified as Z
import Codec.Picture (Image(..), PixelRGBA8(..), convertRGBA8, generateImage)
import Codec.Picture qualified as JP
import Codec.Picture.Spng
import Control.Monad (forM_)
import Data.Bits (shiftL, xor, (.|.))
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft)
import Data.Vector.Storable qualified as V
import Data.Word (Word64, Word8)
import Test.Tasty.HUnit (assertBool, assertFailure, (@?=))

unit_encodeRoundTrip :: IO ()
unit_encodeRoundTrip = forM_ encodings \(size, filtering) -> do
  let image = gradient size
  encoded <- encodePng (EncodeOptions 9 filtering Nothing) image >>= either assertFailure pure
  fmap (imageData . convertRGBA8) (JP.decodePng encoded) @?= Right (imageData image)
  embeddedProfile encoded @?= Nothing

unit_encodeSameOnEveryPlatform :: IO ()
unit_encodeSameOnEveryPlatform = do
  pngs <- mapM (\(size, filtering) -> encodePng (EncodeOptions 9 filtering Nothing) (gradient size) >>= either assertFailure pure) encodings
  foldl (B.foldl' fnv1a) fnvOffset pngs @?= 2357105111401705807

unit_encodeInvalid :: IO ()
unit_encodeInvalid = do
  encodePng (EncodeOptions 10 True Nothing) (gradient (2, 2)) >>= (@?= Left "invalid encode options")
  encodePng (EncodeOptions (-1) True Nothing) (gradient (2, 2)) >>= (@?= Left "invalid encode options")
  encodePng (EncodeOptions 9 True Nothing) (Image 0 0 V.empty) >>= assertBool "0x0 image encoded" . isLeft
  encodePng (EncodeOptions 9 True Nothing) (Image 2 2 (V.replicate 15 0)) >>= assertBool "short image data encoded" . isLeft
  encodePng (EncodeOptions 9 True (Just "")) (gradient (2, 2)) >>= (@?= Left "invalid chunk length")

unit_iccProfile :: IO ()
unit_iccProfile = do
  let profile = fst $ B.unfoldrN 1048576 (\b -> Just (b, b + 1)) (0 :: Word8)
      image = gradient (7, 5)
  encoded <- encodePng (EncodeOptions 9 True (Just profile)) image >>= either assertFailure pure
  assertBool "profile named ICC Profile" $ "iCCPICC Profile\0\0" `B.isInfixOf` encoded
  embeddedProfile encoded @?= Just profile
  fmap (imageData . convertRGBA8) (JP.decodePng encoded) @?= Right (imageData image)

encodings :: [((Int, Int), Bool)]
encodings = [(size, filtering) | size <- [(1, 1), (2, 1), (3, 3), (7, 5), (31, 17), (64, 48), (255, 3)], filtering <- [True, False]]

gradient :: (Int, Int) -> Image PixelRGBA8
gradient (w, h) = generateImage (\x y -> PixelRGBA8 (fromIntegral $ x * 7 + y * 3) (fromIntegral $ x * y) (fromIntegral $ x + y * 11) (fromIntegral $ x * 5 + y * 13)) w h

fnv1a :: Word64 -> Word8 -> Word64
fnv1a h b = (h `xor` fromIntegral b) * 1099511628211

fnvOffset :: Word64
fnvOffset = 14695981039346656037

embeddedProfile :: B.ByteString -> Maybe B.ByteString
embeddedProfile png = profile <$> lookup "iCCP" (chunks $ B.drop 8 png)
  where
    profile body = BL.toStrict $ Z.decompress $ BL.fromStrict $ B.drop 2 $ B.dropWhile (/= 0) body
    chunks s
      | B.length s < 12 = []
      | otherwise = (B.take 4 (B.drop 4 s), B.take size (B.drop 8 s)) : chunks (B.drop (12 + size) s)
      where
        size = B.foldl' (\n b -> n `shiftL` 8 .|. fromIntegral b) 0 (B.take 4 s)
